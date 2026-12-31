import Cocoa
import Combine
import FlutterMacOS
import SwiftUI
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

  /// The window is measured on the monotonic uptime clock, so a wall-clock
  /// jump can neither shorten nor extend it. `lastCloseUptime` and the
  /// injected form are the deterministic seam the tests drive.
  func testReopenSuppressionIsStrictlyShorterThanPointTwoSeconds() throws {
    XCTAssertFalse(controller.closedRecently)

    controller.popoverDidClose(
      Notification(name: NSPopover.didCloseNotification, object: nil)
    )
    let closedAt = try XCTUnwrap(controller.lastCloseUptime)

    XCTAssertTrue(
      controller.closedRecently,
      "a close that just happened must suppress the next open"
    )
    XCTAssertTrue(controller.closedRecently(atUptime: closedAt))
    XCTAssertTrue(controller.closedRecently(atUptime: closedAt + 0.199))
    XCTAssertFalse(
      controller.closedRecently(atUptime: closedAt + 0.2),
      "0.2 s after the close is already outside the window"
    )
    XCTAssertFalse(controller.closedRecently(atUptime: closedAt + 0.201))

    // One Double step below the threshold is still inside, one step above is
    // outside: the comparison stays strict at the exact boundary.
    let threshold = closedAt + MenuBarPopoverController.reopenSuppressionInterval
    XCTAssertTrue(controller.closedRecently(atUptime: threshold.nextDown))
    XCTAssertFalse(controller.closedRecently(atUptime: threshold.nextUp))
  }

  func testReopenSuppressionTracksTheMonotonicClockNotTheWallClock() throws {
    let before = ProcessInfo.processInfo.systemUptime
    controller.popoverDidClose(
      Notification(name: NSPopover.didCloseNotification, object: nil)
    )
    let after = ProcessInfo.processInfo.systemUptime
    let closedAt = try XCTUnwrap(controller.lastCloseUptime)

    // A wall-clock timestamp is an epoch-sized number and would fall outside
    // any plausible uptime window.
    XCTAssertGreaterThanOrEqual(closedAt, before)
    XCTAssertLessThanOrEqual(closedAt, after)

    // The suppression follows the recorded uptime only: a far-future instant
    // is outside the window, and no wall-clock value is consulted.
    XCTAssertFalse(controller.closedRecently(atUptime: closedAt + 3600))
  }

  // MARK: - Context updates (phase 3B)

  private func alert(_ index: Int) -> MenuBarAlertPresentation {
    MenuBarAlertPresentation(
      id: UUID(),
      timeText: String(format: "10:%02d", index),
      title: "提醒 \(index)",
      body: "第 \(index) 条提醒"
    )
  }

  /// A closed controller stages the context; the open flush re-measures it.
  /// The idle panel is 320 pt with one transport row; the single-line error
  /// banner adds `errorLineHeight` plus 20 pt of padding and margin.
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
    controller.flushPendingContextForTesting()
    // The deferred measurement runs after SwiftUI applies the new model.
    _ = spinRunLoop(until: { false }, timeout: 0.1)

    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 1,
      alertCount: 0
    )
    XCTAssertEqual(oracle, 320 + MenuBarPopoverMetrics.errorLineHeight + 20)
    XCTAssertEqual(controller.popover.contentSize.width, 360)
    XCTAssertEqual(
      controller.popover.contentSize.height,
      oracle,
      accuracy: 0.5,
      "one transport row (320 pt) plus a single-line error banner"
    )
    XCTAssertGreaterThanOrEqual(
      controller.popover.contentSize.height,
      MenuBarPopoverMetrics.minHeight
    )
    XCTAssertLessThanOrEqual(
      controller.popover.contentSize.height,
      MenuBarPopoverMetrics.maxHeight
    )
  }

  /// The live hosting view owns the row budget: a one-row idle context is the
  /// 320 pt oracle; a recording context replaces that row with the live card
  /// and lands at 422 pt. Measuring the view (instead of only recomputing the
  /// constants) catches a row that wraps, gains padding or loses its fixed
  /// frame.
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
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    XCTAssertEqual(controller.popover.contentSize.width, 360)
    let oneRowHeight = controller.popover.contentSize.height

    controller.update(context: twoRows)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    XCTAssertEqual(controller.popover.contentSize.width, 360)
    let twoRowHeight = controller.popover.contentSize.height

    let oneRowOracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1
    )
    let twoRowOracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: true,
      rowCount: 2
    )
    XCTAssertEqual(oneRowOracle, 320)
    XCTAssertEqual(twoRowOracle, 422)
    XCTAssertEqual(
      oneRowHeight,
      oneRowOracle,
      accuracy: 0.5,
      "idle panel must match the 320 pt oracle"
    )
    XCTAssertEqual(
      twoRowHeight,
      twoRowOracle,
      accuracy: 0.5,
      "recording panel swaps the 34 pt action row for the 90 + 12 + 34 live block"
    )
    XCTAssertEqual(
      twoRowHeight - oneRowHeight,
      MenuBarPopoverMetrics.liveCardHeight
        + MenuBarPopoverMetrics.opsMarginTop
        + MenuBarPopoverMetrics.opsHeight
        - MenuBarPopoverMetrics.actionRowHeight,
      accuracy: 0.5
    )
    for height in [oneRowHeight, twoRowHeight] {
      XCTAssertGreaterThanOrEqual(height, MenuBarPopoverMetrics.minHeight)
      XCTAssertLessThanOrEqual(height, MenuBarPopoverMetrics.maxHeight)
    }
  }

  /// While the popover is closed, updates are staged instead of written to
  /// SwiftUI: the newest value wins, an identical value clears the stage, and
  /// opening flushes exactly the latest context (A → B → A must leave A).
  func testClosedUpdatesAreStagedAndTheOpenFlushUsesTheLatestContext() {
    XCTAssertFalse(controller.isShown)
    let a = MenuBarPopoverContext(connected: true, stateLabel: "已连接")
    let b = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "录音中"
    )

    controller.update(context: a)
    XCTAssertEqual(controller.pendingContextForTesting, a)
    XCTAssertEqual(
      controller.contextForTesting,
      .preSnapshot,
      "a closed popover must not repaint"
    )
    let closedHeight = controller.popover.contentSize.height

    controller.update(context: b)
    XCTAssertEqual(
      controller.pendingContextForTesting,
      b,
      "the newest value overwrites the staged one"
    )
    XCTAssertEqual(
      controller.popover.contentSize.height,
      closedHeight,
      "a staged update must not re-measure before the popover opens"
    )

    controller.update(context: a)
    XCTAssertEqual(
      controller.pendingContextForTesting,
      a,
      "A → B → A must leave A, not B"
    )

    controller.update(context: .preSnapshot)
    XCTAssertNil(
      controller.pendingContextForTesting,
      "a staged value equal to the applied one clears the stage"
    )

    controller.update(context: b)
    controller.flushPendingContextForTesting()
    XCTAssertEqual(controller.contextForTesting, b)
    XCTAssertNil(
      controller.pendingContextForTesting,
      "the flush must consume the staged context"
    )
  }

  /// `popoverWillShow` flushes the staged context before the first frame and
  /// calls the `onWillShow` hook exactly once; that hook is where the alerts
  /// are marked read. `popoverDidShow` must not fire it again.
  func testPopoverWillShowFlushesAndInvokesTheWillShowHook() {
    var hookCalls = 0
    controller.onWillShow = { hookCalls += 1 }
    let context = MenuBarPopoverContext(connected: true, stateLabel: "已连接")
    controller.update(context: context)
    XCTAssertEqual(controller.contextForTesting, .preSnapshot)

    controller.popoverWillShow(
      Notification(name: NSPopover.willShowNotification, object: nil)
    )
    XCTAssertEqual(
      controller.contextForTesting,
      context,
      "the show path flushes the staged value"
    )
    XCTAssertNil(controller.pendingContextForTesting)
    XCTAssertEqual(hookCalls, 1)

    controller.popoverDidShow(
      Notification(name: NSPopover.didShowNotification, object: nil)
    )
    XCTAssertEqual(
      hookCalls,
      1,
      "didShow must not fire the will-show hook again"
    )
  }

  /// The alert section is measured by the live view: one alert is 386 pt and
  /// two alerts are 426 pt; only five alerts reach the 520 pt ceiling.
  func testRecentAlertsGrowThePanelAndClampAtTheCeiling() {
    let base = MenuBarPopoverContext(connected: true, stateLabel: "已连接")
    let oneAlert = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      recentAlerts: [alert(1)]
    )
    let twoAlerts = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      recentAlerts: [alert(1), alert(2)]
    )

    controller.update(context: base)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    let baseHeight = controller.popover.contentSize.height
    XCTAssertEqual(baseHeight, 320, accuracy: 0.5)

    controller.update(context: oneAlert)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    let oneAlertOracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 0,
      alertCount: 1
    )
    XCTAssertEqual(oneAlertOracle, 386)
    XCTAssertEqual(
      controller.popover.contentSize.height,
      oneAlertOracle,
      accuracy: 0.5,
      "one alert adds a 12 pt margin, a 16 pt caption strip and a 38 pt row"
    )

    controller.update(context: twoAlerts)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    let twoAlertOracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 0,
      alertCount: 2
    )
    XCTAssertEqual(twoAlertOracle, 426)
    XCTAssertEqual(
      controller.popover.contentSize.height,
      twoAlertOracle,
      accuracy: 0.5,
      "two alerts add a 38 pt row and the 2 pt gap without reaching the ceiling"
    )

    let fiveAlerts = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      canStart: true,
      recentAlerts: [alert(1), alert(2), alert(3), alert(4), alert(5)]
    )
    controller.update(context: fiveAlerts)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    XCTAssertEqual(
      controller.popover.contentSize.height,
      MenuBarPopoverMetrics.maxHeight,
      accuracy: 0.5,
      "five alerts stay clamped to the 520 pt ceiling"
    )
    // Verify the pinned footer stays at the bottom of the 520 pt panel rather
    // than being pushed below the fold by recent alerts.
    if let rootView = controller.popover.contentViewController?.view {
      rootView.frame = NSRect(
        origin: .zero,
        size: NSSize(
          width: MenuBarPopoverMetrics.width,
          height: MenuBarPopoverMetrics.maxHeight
        )
      )
      rootView.layoutSubtreeIfNeeded()
      func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for subview in view.subviews {
          if let found = findScrollView(in: subview) { return found }
        }
        return nil
      }
      if let scrollView = findScrollView(in: rootView) {
        let scrollRectInRoot = scrollView.convert(scrollView.bounds, to: rootView)
        // The pinned footer occupies separator (1) + the 40 pt link row plus
        // the 8 pt bottom padding = 49 pt outside the scroll view.
        let expectedFooterHeight =
          MenuBarPopoverMetrics.separatorHeight
          + MenuBarPopoverMetrics.footerRowHeight
          + MenuBarPopoverMetrics.bottomPadding
        XCTAssertEqual(expectedFooterHeight, 49)
        XCTAssertLessThanOrEqual(
          scrollRectInRoot.height,
          MenuBarPopoverMetrics.maxHeight - expectedFooterHeight + 2.0,
          "scroll area must leave room for the pinned footer inside 520 pt"
        )
      }
    }
  }

  // MARK: - "更多…" row anchor

  /// Hosts the production `MenuBarMenuAnchorView` representable and returns
  /// the AppKit anchor it publishes. The footer row backs itself with this
  /// representable, so the test measures the real view rather than a synthetic
  /// `NSView` whose coordinate system need not match.
  private func makeFooterMenuAnchor(
    size: NSSize = NSSize(width: 88, height: 18)
  ) throws -> (host: NSHostingView<MenuBarMenuAnchorView>, view: NSView) {
    let anchor = MenuBarMenuAnchor()
    let host = NSHostingView(rootView: MenuBarMenuAnchorView(anchor: anchor))
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    let view = try XCTUnwrap(
      anchor.view,
      "the footer representable must publish its backing AppKit view"
    )
    addTeardownBlock {
      host.removeFromSuperview()
    }
    return (host, view)
  }

  func testFooterMenuAnchorsToTheProvidedViewWithoutClosing() throws {
    // The menu-anchor assertions do not require a shown popover. When the
    // window server refuses to show one (headless runs), fall back to the
    // Debug-build-only opening seam; the popover stays closed in that case and
    // `wasShown` keeps the "does not close" assertion meaningful.
    if !showPopover() {
      controller.allowsHeadlessMenuForTesting = true
    }
    defer { controller.allowsHeadlessMenuForTesting = false }
    let wasShown = controller.isShown

    let (_, anchor) = try makeFooterMenuAnchor()
    // The anchor must use the same top-left coordinate system as the SwiftUI
    // row above it. In AppKit's default bottom-left system the pop-up point
    // would land above the row and the menu would cover the footer.
    XCTAssertTrue(
      anchor.isFlipped,
      "the menu anchor must use top-left origin coordinates"
    )
    XCTAssertEqual(anchor.bounds.minY, 0)
    XCTAssertEqual(anchor.bounds.height, 18, accuracy: 0.5)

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
    let point = try XCTUnwrap(presentedPoint)
    XCTAssertEqual(point.x, anchor.bounds.minX)
    XCTAssertEqual(
      point.y,
      anchor.bounds.maxY + MenuBarPopoverMetrics.menuAnchorGap
    )
    // In the flipped coordinate space `maxY` is the button's bottom edge, so
    // the menu opens `menuAnchorGap` below it instead of on top of it.
    XCTAssertEqual(
      point.y - anchor.bounds.maxY,
      MenuBarPopoverMetrics.menuAnchorGap,
      accuracy: 0.5
    )
    XCTAssertGreaterThan(
      point.y,
      anchor.bounds.maxY,
      "the pop-up point must sit below the row's bottom edge"
    )
    XCTAssertFalse(
      anchor.bounds.contains(point),
      "the pop-up point must stay outside the row so the menu cannot cover it"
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

  // MARK: - Theme mode

  /// The controller starts in `.system` and maps each mode to its AppKit
  /// appearance without ever measuring the panel.
  func testThemeModeDefaultsToSystemAndAppliesEachAppearance() {
    XCTAssertEqual(controller.themeMode, .system)
    XCTAssertNil(controller.popover.appearance)
    XCTAssertEqual(MenuBarThemeMode.system.rawValue, "system")
    XCTAssertNil(MenuBarThemeMode.system.nsAppearance)
    XCTAssertEqual(MenuBarThemeMode.light.rawValue, "light")
    XCTAssertEqual(MenuBarThemeMode.light.nsAppearance?.name, .aqua)
    XCTAssertEqual(MenuBarThemeMode.dark.rawValue, "dark")
    XCTAssertEqual(MenuBarThemeMode.dark.nsAppearance?.name, .darkAqua)

    let measuresBefore = controller.layoutMeasureCountForTesting
    controller.setThemeMode(.light)
    XCTAssertEqual(controller.themeMode, .light)
    XCTAssertEqual(controller.popover.appearance?.name, .aqua)
    controller.setThemeMode(.dark)
    XCTAssertEqual(controller.themeMode, .dark)
    XCTAssertEqual(controller.popover.appearance?.name, .darkAqua)
    controller.setThemeMode(.system)
    XCTAssertEqual(controller.themeMode, .system)
    XCTAssertNil(controller.popover.appearance)
    XCTAssertEqual(
      controller.layoutMeasureCountForTesting,
      measuresBefore,
      "changing the theme must never re-measure the popover"
    )
  }

  /// Reapplying the current mode is a true no-op: it does not reassign the
  /// popover's appearance, so a foreign appearance installed in the meantime
  /// survives a redundant `.system` push.
  func testSettingTheSameThemeModeIsANoOp() throws {
    let marker = try XCTUnwrap(NSAppearance(named: .vibrantDark))
    controller.popover.appearance = marker
    let measuresBefore = controller.layoutMeasureCountForTesting

    controller.setThemeMode(.system)
    XCTAssertEqual(controller.themeMode, .system)
    XCTAssertTrue(
      controller.popover.appearance === marker,
      "an unchanged mode must not touch the popover appearance"
    )

    controller.setThemeMode(.dark)
    XCTAssertEqual(controller.popover.appearance?.name, .darkAqua)
    controller.setThemeMode(.dark)
    XCTAssertEqual(controller.themeMode, .dark)
    XCTAssertEqual(controller.popover.appearance?.name, .darkAqua)
    XCTAssertEqual(controller.layoutMeasureCountForTesting, measuresBefore)
  }

  // MARK: - Live level history

  /// The rolling history keeps exactly 24 samples, oldest first, dropping the
  /// oldest value as new ones arrive; it starts at the -96 dB meter floor.
  func testLevelHistoryKeepsTheNewestSamplesInOrderAndCapsAtTwentyFour() {
    XCTAssertEqual(MenuBarLevelHistory.count, 24)
    XCTAssertEqual(MenuBarLevelHistory.floorDb, -96)
    let floor = [Double](repeating: -96, count: 24)
    let history = controller.levelHistory
    XCTAssertEqual(history.samples.count, 24)
    XCTAssertEqual(history.samples, floor)

    history.publishes = true
    for index in 0..<30 {
      history.push(-Double(1 + index))
    }
    XCTAssertEqual(history.samples.count, 24)
    XCTAssertEqual(
      history.samples,
      (7..<31).map { -Double($0) },
      "the last 24 pushed samples survive in push order"
    )
    XCTAssertEqual(history.samples.first, -7, "oldest kept sample at index 0")
    XCTAssertEqual(history.samples.last, -30, "newest sample at the end")

    history.reset()
    XCTAssertEqual(history.samples, floor)
  }

  /// Samples buffer while the popover is closed and only republish while it
  /// is shown; opening publishes the buffer once and closing stops publishing.
  func testLevelHistoryPublishesOnlyWhileThePopoverIsShown() {
    let history = controller.levelHistory
    let floor = [Double](repeating: MenuBarLevelHistory.floorDb, count: 24)
    XCTAssertFalse(history.publishes)

    // Closed: pushes only fill the buffer, and reset only clears the buffer.
    controller.updateLiveLevel(rmsDb: -20)
    XCTAssertEqual(history.samples, floor)
    history.publish()
    XCTAssertEqual(history.samples.last, -20, "publish copies the buffer")
    controller.updateLiveLevel(rmsDb: -40)
    history.reset()
    XCTAssertEqual(history.samples.last, -20, "a closed reset is unpublished")
    history.publish()
    XCTAssertEqual(history.samples, floor)

    XCTAssertTrue(showPopover(), "the host-anchored popover should show")
    XCTAssertTrue(spinRunLoop(until: { history.publishes }, timeout: 2))
    controller.updateLiveLevel(rmsDb: -12)
    XCTAssertEqual(history.samples.last, -12)

    controller.close(animated: false)
    XCTAssertTrue(
      spinRunLoop(
        until: { !self.controller.isShown && !history.publishes },
        timeout: 2
      ),
      "closing must clear the publishes flag"
    )
    controller.updateLiveLevel(rmsDb: -30)
    XCTAssertEqual(
      history.samples.last,
      -12,
      "a closed popover must not republish pushed samples"
    )

    XCTAssertTrue(showPopover(), "the host-anchored popover should show again")
    XCTAssertTrue(spinRunLoop(until: { history.publishes }, timeout: 2))
    XCTAssertEqual(
      history.samples.last,
      -30,
      "the show path publishes the buffered history once"
    )
  }

  /// Level updates never re-measure the panel and never touch the applied
  /// context, even with the popover on screen.
  func testLiveLevelUpdatesNeverRemeasureOrReapplyTheContext() {
    XCTAssertTrue(showPopover(), "the host-anchored popover should show")
    XCTAssertTrue(
      spinRunLoop(until: { self.controller.levelHistory.publishes }, timeout: 2)
    )
    // Let the show path's deferred measurement drain before sampling.
    _ = spinRunLoop(until: { false }, timeout: 0.15)
    let contextBefore = controller.contextForTesting
    let measuresBefore = controller.layoutMeasureCountForTesting
    let widthBefore = controller.popover.contentSize.width
    let heightBefore = controller.popover.contentSize.height

    for tick in 0..<200 {
      controller.updateLiveLevel(rmsDb: -90 + Double(tick % 90))
    }

    XCTAssertEqual(controller.layoutMeasureCountForTesting, measuresBefore)
    XCTAssertEqual(controller.contextForTesting, contextBefore)
    XCTAssertEqual(controller.popover.contentSize.width, widthBefore)
    XCTAssertEqual(controller.popover.contentSize.height, heightBefore)
    XCTAssertEqual(controller.levelHistory.samples.count, 24)
    XCTAssertEqual(controller.levelHistory.samples.last, -90 + Double(199 % 90))
  }

  /// A non-live context resets the history to the floor: leaving recording
  /// or paused clears the published bars while shown.
  func testLeavingTheLiveStateResetsTheLevelHistory() {
    XCTAssertTrue(showPopover(), "the host-anchored popover should show")
    XCTAssertTrue(
      spinRunLoop(until: { self.controller.levelHistory.publishes }, timeout: 2)
    )
    _ = spinRunLoop(until: { false }, timeout: 0.15)
    let floor = [Double](repeating: MenuBarLevelHistory.floorDb, count: 24)

    controller.update(
      context: MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "Recording"
      )
    )
    controller.updateLiveLevel(rmsDb: -18)
    XCTAssertEqual(controller.levelHistory.samples.last, -18)

    controller.update(
      context: MenuBarPopoverContext(
        connected: true,
        paused: true,
        stateLabel: "Paused"
      )
    )
    XCTAssertEqual(
      controller.levelHistory.samples.last,
      -18,
      "paused is still a live take"
    )

    controller.update(
      context: MenuBarPopoverContext(connected: true, stateLabel: "Connected")
    )
    XCTAssertEqual(
      controller.levelHistory.samples,
      floor,
      "an idle context clears the bars"
    )
  }

  /// The same reset clears buffered samples while the popover is closed, so
  /// reopening cannot replay a previous take's levels.
  func testLeavingTheLiveStateResetsBufferedLevelsWhileClosed() {
    let floor = [Double](repeating: MenuBarLevelHistory.floorDb, count: 24)
    controller.update(
      context: MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "Recording"
      )
    )
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    controller.updateLiveLevel(rmsDb: -24)
    XCTAssertEqual(
      controller.levelHistory.samples,
      floor,
      "a closed popover publishes nothing"
    )
    controller.levelHistory.publish()
    XCTAssertEqual(controller.levelHistory.samples.last, -24)

    controller.update(
      context: MenuBarPopoverContext(connected: true, stateLabel: "Connected")
    )
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    controller.levelHistory.publish()
    XCTAssertEqual(
      controller.levelHistory.samples,
      floor,
      "leaving the live state also clears the closed buffer"
    )
  }

  /// A take that ends while the popover is closed and is superseded by a new
  /// take before the next show still clears the buffer: the take-end reset
  /// follows the received contexts, not only the contexts applied on screen.
  func testTakeEndWhileClosedResetsTheLevelHistoryBeforeTheNextShow() {
    let floor = [Double](repeating: MenuBarLevelHistory.floorDb, count: 24)
    XCTAssertFalse(controller.isShown, "the popover starts closed")

    controller.update(
      context: MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "Recording"
      )
    )
    for tick in 0..<30 {
      controller.updateLiveLevel(rmsDb: -Double(1 + tick))
    }

    controller.update(
      context: MenuBarPopoverContext(connected: true, stateLabel: "Connected")
    )
    controller.update(
      context: MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "Recording"
      )
    )
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    controller.levelHistory.publish()
    XCTAssertEqual(
      controller.levelHistory.samples,
      floor,
      "the ended take's buffered levels must not replay under the new take"
    )
  }

  /// Non-finite meter readings are dropped; everything else is clamped to
  /// the meter's [-96, 0] dB range before it reaches the bars.
  func testLiveLevelIgnoresNonFiniteValuesAndClampsToTheMeterRange() {
    let history = controller.levelHistory
    history.publishes = true
    let floor = [Double](repeating: MenuBarLevelHistory.floorDb, count: 24)
    history.reset()

    for nonFinite in [Double.nan, .infinity, -.infinity] {
      controller.updateLiveLevel(rmsDb: nonFinite)
      XCTAssertEqual(
        history.samples,
        floor,
        "a non-finite reading must not reach the history"
      )
    }

    controller.updateLiveLevel(rmsDb: 12)
    XCTAssertEqual(history.samples.last, 0, "above 0 dB clamps to full scale")
    controller.updateLiveLevel(rmsDb: -120)
    XCTAssertEqual(
      history.samples.last,
      MenuBarLevelHistory.floorDb,
      "below the floor clamps to -96 dB"
    )
    controller.updateLiveLevel(rmsDb: -48)
    XCTAssertEqual(history.samples.last, -48, "in-range values pass through")
  }

  /// A level pushed from a background queue is applied on the main thread
  /// after the background call returned: the Combine publication records
  /// both the thread it ran on and its order relative to the call.
  func testLiveLevelUpdatesFromABackgroundThreadHopToTheMainThread() {
    let target = controller!
    let history = target.levelHistory
    history.publishes = true

    let lock = NSLock()
    var events: [String] = []
    var publishedOnMainThread = false
    let published = expectation(description: "background level published")
    let cancellable = history.objectWillChange.sink { _ in
      lock.lock()
      events.append("publish")
      publishedOnMainThread = Thread.isMainThread
      lock.unlock()
      published.fulfill()
    }
    defer { cancellable.cancel() }

    // Hold the main thread until the background call returns, so the
    // main-thread hop cannot run before the call has finished.
    let callReturned = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      target.updateLiveLevel(rmsDb: -33)
      lock.lock()
      events.append("callReturned")
      lock.unlock()
      callReturned.signal()
    }
    XCTAssertEqual(
      callReturned.wait(timeout: .now() + 2),
      .success,
      "the background level call must return"
    )
    wait(for: [published], timeout: 2)
    lock.lock()
    let recorded = events
    lock.unlock()
    XCTAssertEqual(
      recorded,
      ["callReturned", "publish"],
      "the level must publish after the background call returned"
    )
    XCTAssertTrue(
      publishedOnMainThread,
      "the level publication must run on the main thread"
    )
    XCTAssertEqual(history.samples.last, -33)
  }
}

/// The "更多…" footer menu is a compact presentation of the frozen legacy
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
    canUnbind: Bool = false,
    scanning: Bool = false,
    busy: Bool = false,
    recording: Bool = false,
    paused: Bool = false,
    canPause: Bool = false,
    canResume: Bool = false,
    canScan: Bool = false,
    canStopScan: Bool = false
  ) -> [String: Any] {
    [
      "connected": NSNumber(value: connected),
      "bound": NSNumber(value: bound),
      "scanning": NSNumber(value: scanning),
      "busy": NSNumber(value: busy),
      "recording": NSNumber(value: recording),
      "paused": NSNumber(value: paused),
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
      "canPause": NSNumber(value: canPause),
      "canResume": NSNumber(value: canResume),
      "canStop": NSNumber(value: canStop),
      "canDisconnect": NSNumber(value: canDisconnect),
      "canBind": NSNumber(value: canBind),
      "canUnbind": NSNumber(value: canUnbind),
      "canScan": NSNumber(value: canScan),
      "canStopScan": NSNumber(value: canStopScan),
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

  /// One device state for the sound-field visibility checks: the snapshot
  /// that drives `render()` and the top-level indices the compact footer
  /// menu must leave visible for it (connect or disconnect, bind or unbind
  /// when connected, separator 18, quit).
  private struct FooterMenuState {
    let label: String
    let snapshot: [String: Any]
    let compactVisible: [Int]
  }

  /// The seven device states the compact footer menu and the full right-click
  /// menu are checked against.
  private func footerMenuStates() -> [FooterMenuState] {
    [
      FooterMenuState(
        label: "disconnected unbound",
        snapshot: snapshot(),
        compactVisible: [7, 18, 20]
      ),
      FooterMenuState(
        label: "disconnected bound",
        snapshot: snapshot(bound: true, deviceName: "soundcore Work"),
        compactVisible: [7, 18, 20]
      ),
      FooterMenuState(
        label: "scanning",
        snapshot: snapshot(
          stateLabel: "正在扫描…",
          scanning: true,
          canStopScan: true
        ),
        compactVisible: [7, 18, 20]
      ),
      FooterMenuState(
        label: "connected idle",
        snapshot: snapshot(
          connected: true,
          stateLabel: "已连接",
          deviceName: "soundcore Work",
          micBattery: 88,
          canStart: true,
          canDisconnect: true,
          canBind: true
        ),
        compactVisible: [8, 9, 18, 20]
      ),
      FooterMenuState(
        label: "recording",
        snapshot: snapshot(
          connected: true,
          bound: true,
          stateLabel: "录音中",
          deviceName: "soundcore Work",
          micBattery: 88,
          canStop: true,
          recording: true,
          canPause: true
        ),
        compactVisible: [8, 10, 18, 20]
      ),
      FooterMenuState(
        label: "paused",
        snapshot: snapshot(
          connected: true,
          bound: true,
          stateLabel: "已暂停",
          deviceName: "soundcore Work",
          micBattery: 88,
          canStop: true,
          paused: true,
          canResume: true
        ),
        compactVisible: [8, 10, 18, 20]
      ),
      FooterMenuState(
        label: "take unknown",
        snapshot: snapshot(
          connected: true,
          bound: true,
          stateLabel: "录音状态待确认",
          deviceName: "soundcore Work",
          micBattery: 88,
          canStart: true,
          canStop: true
        ),
        compactVisible: [8, 10, 18, 20]
      ),
    ]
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
    // Re-applying the same snapshot must not change the restored menu.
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

  // MARK: - Legacy connection entries

  /// The popover no longer owns the unreachable 断开/绑定/解绑/声场 commands.
  /// The legacy menu must still own them: the rows keep their selectors and stay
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

  /// 声场模式 is legacy-menu only. The menu keeps the four frozen
  /// modes, exactly one checkmark, and ignores ids the controller does not
  /// know. The menu entries are the same four options the popover chips
  /// render, in the same order.
  func testLegacyAudioProfileMenuKeepsTheFourModesAndOneCheckmark() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let profile = menu.items[17]
    XCTAssertEqual(profile.title, "声场模式")
    let submenu = try XCTUnwrap(profile.submenu)
    XCTAssertEqual(submenu.items.map(\.title), ["远端", "衣领", "贴嘴", "原声"])
    XCTAssertEqual(
      submenu.items.compactMap { $0.representedObject as? String },
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(
      submenu.items.map(\.title),
      MenuBarProfileOptions.all.map(\.title),
      "the legacy menu and the popover chips share one option list"
    )
    XCTAssertEqual(
      submenu.items.compactMap { $0.representedObject as? String },
      MenuBarProfileOptions.all.map(\.id)
    )
    XCTAssertEqual(
      submenu.items.map(\.state),
      [.off, .on, .off, .off],
      "the initial currentProfile is 衣领"
    )

    // A snapshot profile moves the single checkmark.
    controller.applySnapshotForTesting(snapshot(audioProfile: "far"))
    XCTAssertEqual(submenu.items.map(\.state), [.on, .off, .off, .off])

    // The bypass mode follows the same single-checkmark rule.
    controller.applySnapshotForTesting(snapshot(audioProfile: "off"))
    XCTAssertEqual(submenu.items.map(\.state), [.off, .off, .off, .on])

    // Unknown and empty ids must not clear the existing checkmark.
    controller.applySnapshotForTesting(snapshot(audioProfile: "bogus"))
    XCTAssertEqual(submenu.items.map(\.state), [.off, .off, .off, .on])
    controller.applySnapshotForTesting(snapshot(audioProfile: ""))
    XCTAssertEqual(submenu.items.map(\.state), [.off, .off, .off, .on])
  }

  /// The one-tap sound-field action reuses the legacy command path: the
  /// checkmark moves exactly as it does from the menu, and an unknown id keeps
  /// the current selection instead of clearing it.
  func testPopoverActionSetAudioProfileMovesTheLegacyCheckmark() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let submenu = try XCTUnwrap(menu.items[17].submenu)
    XCTAssertEqual(submenu.items.map(\.state), [.off, .on, .off, .off])

    controller.handlePopoverActionForTesting(.setAudioProfile("off"))
    XCTAssertEqual(submenu.items.map(\.state), [.off, .off, .off, .on])

    controller.handlePopoverActionForTesting(.setAudioProfile("far"))
    XCTAssertEqual(submenu.items.map(\.state), [.on, .off, .off, .off])

    controller.handlePopoverActionForTesting(.setAudioProfile("bogus"))
    XCTAssertEqual(
      submenu.items.map(\.state),
      [.on, .off, .off, .off],
      "an unknown chip id must not clear the checkmark"
    )
  }

  // MARK: - Sound field visibility

  /// The popover already offers the sound field, so the footer menu hides
  /// the sound-field group and the separator right before it while keeping
  /// the separator after it as the rule before Quit.
  func testCompactFooterMenuHidesTheSoundFieldGroupAndItsLeadingSeparator() {
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    for state in footerMenuStates() {
      controller.applySnapshotForTesting(state.snapshot)
      var presenterRan = false
      controller.showFooterMenuForTesting(anchoredTo: anchor) { menu, _, _ in
        presenterRan = true
        XCTAssertTrue(
          menu.items[16].isHidden,
          "\(state.label): items[16] must stay hidden in the footer menu"
        )
        XCTAssertTrue(
          menu.items[17].isHidden,
          "\(state.label): items[17] must stay hidden in the footer menu"
        )
        XCTAssertFalse(
          menu.items[18].isHidden,
          "\(state.label): items[18] must stay visible in the footer menu"
        )
      }
      XCTAssertTrue(presenterRan, "\(state.label): the footer presenter must run")
    }
  }

  /// Per device state the compact footer menu shows only the advanced rows
  /// the popover does not offer, one separator and Quit.
  func testCompactFooterMenuVisibleItemsAreOnlyTheAdvancedOnes() {
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    for state in footerMenuStates() {
      controller.applySnapshotForTesting(state.snapshot)
      var presenterRan = false
      controller.showFooterMenuForTesting(anchoredTo: anchor) { [unowned self] menu, _, _ in
        presenterRan = true
        XCTAssertEqual(
          self.visibleIndices(in: menu),
          state.compactVisible,
          "\(state.label): the footer menu keeps only the advanced rows"
        )
        self.assertNoOrphanSeparators(menu, "\(state.label) footer menu")
      }
      XCTAssertTrue(presenterRan, "\(state.label): the footer presenter must run")
    }
  }

  /// The real footer presentation ("更多…") recomputes the same compact shape
  /// for every snapshot applied while the menu tracks, and closing it
  /// restores the sound-field group.
  func testCompactFooterMenuKeepsItsShapeInsideTheFooterPresentation() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "已连接",
        deviceName: "soundcore Work"
      )
    )
    let states = footerMenuStates()
    var presenterRan = false
    controller.showFooterMenuForTesting(anchoredTo: anchor) { [unowned self] presented, _, _ in
      presenterRan = true
      XCTAssertTrue(
        self.controller.popoverControllerForTesting?.isMenuTracking == true,
        "the footer presentation must be tracking"
      )
      for state in states {
        self.controller.applySnapshotForTesting(state.snapshot)
        XCTAssertEqual(
          self.visibleIndices(in: presented),
          state.compactVisible,
          "\(state.label): the footer presentation keeps only the advanced rows"
        )
        self.assertNoOrphanSeparators(
          presented,
          "\(state.label) in the footer presentation"
        )
      }
    }
    XCTAssertTrue(presenterRan, "the footer presenter must run")
    XCTAssertEqual(menu.items.count, 21)
    for index in [16, 17, 18] {
      XCTAssertFalse(
        menu.items[index].isHidden,
        "items[\(index)] must return to the full menu when the footer presentation ends"
      )
    }
  }

  /// Closing the footer presentation restores the full right-click menu:
  /// items 16, 17 and 18 come back, the submenu keeps its four modes and the
  /// selected check mark, and no item was removed.
  func testFullMenuKeepsTheSoundFieldGroupAfterTheFooterMenuCloses() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "已连接",
        deviceName: "soundcore Work",
        audioProfile: "far"
      )
    )
    var presenterRan = false
    controller.showFooterMenuForTesting(anchoredTo: anchor) { _, _, _ in
      presenterRan = true
    }
    XCTAssertTrue(presenterRan, "the footer presenter must run")
    XCTAssertEqual(menu.items.count, 21)
    for index in [16, 17, 18] {
      XCTAssertFalse(
        menu.items[index].isHidden,
        "items[\(index)] must be visible again after the footer menu closes"
      )
    }
    XCTAssertTrue(menu.items[16].isSeparatorItem)
    XCTAssertTrue(menu.items[18].isSeparatorItem)
    let profile = menu.items[17]
    XCTAssertEqual(profile.title, "声场模式")
    let submenu = try XCTUnwrap(profile.submenu)
    XCTAssertEqual(submenu.items.map(\.title), ["远端", "衣领", "贴嘴", "原声"])
    XCTAssertEqual(
      submenu.items.compactMap { $0.representedObject as? String },
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(
      submenu.items.map(\.state),
      [.on, .off, .off, .off],
      "the selected check mark must survive the footer presentation"
    )
  }

  /// The right-click menu never hides the sound-field group or either of its
  /// separators, whatever the device state is.
  func testFullMenuNeverHidesTheSoundFieldGroup() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    for state in footerMenuStates() {
      controller.applySnapshotForTesting(state.snapshot)
      for index in [16, 17, 18] {
        XCTAssertFalse(
          menu.items[index].isHidden,
          "\(state.label): items[\(index)] must stay visible in the full menu"
        )
      }
      XCTAssertEqual(menu.items.count, 21, "\(state.label): the menu keeps all items")
      assertNoOrphanSeparators(menu, "\(state.label) full menu")
    }
  }

  // MARK: - Read-only takes in the legacy menu

  /// A device-button take is read-only: the App may not pause, resume or end
  /// it, so items 13-15 stay visible but disabled for both the recording and
  /// the paused snapshot, and the popover context carries the same three
  /// capabilities as false for the disabled cards. A controllable App take
  /// keeps pause and stop enabled and leaves resume disabled.
  func testReadOnlyDeviceTakeDisablesPauseAndStopItems() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let pause = menu.items[13]
    let resume = menu.items[14]
    let stop = menu.items[15]
    let popover = try XCTUnwrap(controller.popoverControllerForTesting)

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "录音中",
        status: "设备按键发起，请在录音豆上按键结束",
        recording: true,
        canPause: false,
        canResume: false
      )
    )
    for (item, name) in [(pause, "pause"), (resume, "resume"), (stop, "stop")] {
      XCTAssertFalse(item.isHidden, "\(name) stays visible in the full menu")
      XCTAssertFalse(item.isEnabled, "\(name) is disabled for a read-only recording")
    }
    popover.flushPendingContextForTesting()
    let readOnlyRecording = popover.contextForTesting
    XCTAssertTrue(readOnlyRecording.recording)
    XCTAssertFalse(readOnlyRecording.paused)
    XCTAssertFalse(
      readOnlyRecording.canPause,
      "the popover offers no pause for a read-only recording"
    )
    XCTAssertFalse(
      readOnlyRecording.canResume,
      "the popover offers no resume for a read-only recording"
    )
    XCTAssertFalse(
      readOnlyRecording.canStop,
      "the popover offers no stop for a read-only recording"
    )
    XCTAssertEqual(
      readOnlyRecording.status,
      "设备按键发起，请在录音豆上按键结束"
    )
    XCTAssertEqual(
      readOnlyRecording.transportRowIDs,
      [.stopRecording, .pauseRecording]
    )

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "录音中",
        status: "正在收录音频",
        canStop: true,
        recording: true,
        canPause: true,
        canResume: false
      )
    )
    XCTAssertTrue(pause.isEnabled, "a controllable recording keeps pause enabled")
    XCTAssertTrue(stop.isEnabled, "a controllable recording keeps stop enabled")
    XCTAssertFalse(resume.isEnabled, "resume has no paused take to continue")
    popover.flushPendingContextForTesting()
    let controllableRecording = popover.contextForTesting
    XCTAssertTrue(controllableRecording.recording)
    XCTAssertFalse(controllableRecording.paused)
    XCTAssertTrue(
      controllableRecording.canPause,
      "the popover offers pause for a controllable recording"
    )
    XCTAssertTrue(
      controllableRecording.canStop,
      "the popover offers stop for a controllable recording"
    )
    XCTAssertEqual(controllableRecording.status, "正在收录音频")
    XCTAssertEqual(
      controllableRecording.transportRowIDs,
      [.stopRecording, .pauseRecording]
    )

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "已暂停",
        status: "设备按键发起，请在录音豆上继续或结束",
        paused: true,
        canPause: false,
        canResume: false
      )
    )
    for (item, name) in [(pause, "pause"), (resume, "resume"), (stop, "stop")] {
      XCTAssertFalse(item.isHidden, "\(name) stays visible in the full menu")
      XCTAssertFalse(item.isEnabled, "\(name) is disabled for a read-only paused take")
    }
    popover.flushPendingContextForTesting()
    let readOnlyPaused = popover.contextForTesting
    XCTAssertTrue(readOnlyPaused.paused)
    XCTAssertFalse(readOnlyPaused.recording)
    XCTAssertFalse(
      readOnlyPaused.canPause,
      "the popover offers no pause for a read-only paused take"
    )
    XCTAssertFalse(
      readOnlyPaused.canResume,
      "the popover offers no resume for a read-only paused take"
    )
    XCTAssertFalse(
      readOnlyPaused.canStop,
      "the popover offers no stop for a read-only paused take"
    )
    XCTAssertEqual(
      readOnlyPaused.status,
      "设备按键发起，请在录音豆上继续或结束"
    )
    XCTAssertEqual(
      readOnlyPaused.transportRowIDs,
      [.stopRecording, .resumeRecording]
    )
  }
}

/// Status-item rendering: the template symbol is built once per name and the
/// unread dot is a separate subview, so an incoming alert never rebuilds the
/// icon. The controller is a dedicated instance; the host app's own status
/// item is never touched.
final class MenuBarStatusItemRenderingTests: XCTestCase {
  private var controller: MenuBarController!

  override func setUpWithError() throws {
    try super.setUpWithError()
    controller = MenuBarController()
    controller.installForTesting()
  }

  override func tearDownWithError() throws {
    controller.uninstallForTesting()
    controller = nil
    try super.tearDownWithError()
  }

  /// Only the keys the render path reads; `applySnapshot` merges, so every
  /// call passes the flags it wants explicitly.
  private func snapshot(
    connected: Bool = false,
    recording: Bool = false,
    stateLabel: String = "未连接",
    status: String? = nil
  ) -> [String: Any] {
    [
      "connected": NSNumber(value: connected),
      "recording": NSNumber(value: recording),
      "stateLabel": stateLabel,
      "status": status.map { $0 as Any } ?? NSNull(),
    ]
  }

  func testTheStatusItemReusesTheCachedSymbolImage() {
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      1,
      "install builds the waveform icon once and its first render reuses it"
    )

    controller.applySnapshotForTesting(
      snapshot(connected: true, recording: true, stateLabel: "录音中")
    )
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      2,
      "the recording state builds record.circle.fill once"
    )

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        recording: true,
        stateLabel: "录音中",
        status: "已录 00:12"
      )
    )
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      2,
      "a status-text-only update must hit the symbol cache"
    )

    controller.applySnapshotForTesting(snapshot())
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      2,
      "the idle waveform was already built at install"
    )

    controller.applySnapshotForTesting(snapshot(stateLabel: "正在连接…"))
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      3,
      "connecting builds the antenna symbol once"
    )
  }

  func testTheUnreadBadgeIsASeparateSubviewAndNeverRebuildsTheSymbol() throws {
    let button = try XCTUnwrap(controller.statusItemForTesting?.button)
    let badge = try XCTUnwrap(
      button.subviews.first { $0.accessibilityLabel() == "有未读提醒" },
      "the unread dot must be an initially hidden subview of the status button"
    )
    XCTAssertEqual(badge.accessibilityRole(), .staticText)
    XCTAssertTrue(badge.isHidden)
    XCTAssertTrue(controller.alertBadgeIsHiddenForTesting)
    let builds = controller.symbolImageBuildsForTesting

    let recent = [
      MenuBarAlertPresentation(
        id: UUID(),
        timeText: "10:24",
        title: "设备已断开",
        body: "录音已停止"
      ),
    ]
    controller.applyAlertStateForTesting(unreadCount: 2, recent: recent)
    XCTAssertFalse(badge.isHidden, "unread alerts must show the dot")
    XCTAssertFalse(controller.alertBadgeIsHiddenForTesting)
    XCTAssertEqual(controller.notificationRecentForTesting, recent)
    XCTAssertEqual(
      controller.symbolImageBuildsForTesting,
      builds,
      "toggling the dot must not rebuild the status icon"
    )

    controller.applyAlertStateForTesting(unreadCount: 0, recent: recent)
    XCTAssertTrue(badge.isHidden, "clearing the unread count hides the dot")
    XCTAssertTrue(controller.alertBadgeIsHiddenForTesting)
    XCTAssertEqual(
      controller.notificationRecentForTesting,
      recent,
      "marking alerts read keeps the recent list"
    )
    XCTAssertEqual(controller.symbolImageBuildsForTesting, builds)
  }
}

/// The default-input probe is an injectable instance, never a direct
/// `AudioInputMonitor.shared` call inside `MenuBarController`. The app-hosted
/// RunnerTests host has already installed `MenuBarController.shared` and
/// started monitoring on the shared probe, so these tests only compare the
/// host's `isMonitoring` before/after and assert on their own fake.
private final class FakeAudioInputMonitor: AudioInputMonitoring {
  var status = AudioInputStatus.unsupported
  var isMonitoring = false

  private(set) var startCalls = 0
  private(set) var stopCalls = 0
  private(set) var refreshCalls = 0
  private(set) var refreshAsyncCalls = 0
  private(set) var setDefaultCalls = 0
  private(set) var setDefaultAsyncCalls = 0
  var setDefaultResult = false

  func refresh() -> AudioInputStatus {
    refreshCalls += 1
    return status
  }

  func refreshAsync(completion: @escaping (AudioInputStatus) -> Void) {
    refreshAsyncCalls += 1
    let value = status
    DispatchQueue.main.async { completion(value) }
  }

  func startMonitoring(onChange: @escaping (AudioInputStatus) -> Void) {
    startCalls += 1
    isMonitoring = true
  }

  func stopMonitoring() {
    stopCalls += 1
    isMonitoring = false
  }

  func setAsDefault() -> Bool {
    setDefaultCalls += 1
    return setDefaultResult
  }

  func setAsDefaultAsync(completion: @escaping (Bool) -> Void) {
    setDefaultAsyncCalls += 1
    let result = setDefaultResult
    DispatchQueue.main.async { completion(result) }
  }
}

final class MenuBarAudioInputMonitorTests: XCTestCase {
  /// The test seam owns a status item but never a probe.
  func testInstallAndTeardownLeaveTheHostMonitorUntouched() {
    let before = AudioInputMonitor.shared.isMonitoring

    let controller = MenuBarController()
    let fake = FakeAudioInputMonitor()
    controller.audioInputMonitor = fake
    controller.installForTesting()
    XCTAssertEqual(
      fake.startCalls,
      0,
      "installForTesting must not start a probe"
    )
    controller.uninstallForTesting()
    XCTAssertEqual(
      fake.stopCalls,
      0,
      "teardown must not stop a probe it never started"
    )
    XCTAssertEqual(
      AudioInputMonitor.shared.isMonitoring,
      before,
      "a test-owned controller must never change the host app's monitor"
    )
  }

  func testStopAudioInputMonitoringStopsOnlyTheInjectedInstance() {
    let before = AudioInputMonitor.shared.isMonitoring

    let controller = MenuBarController()
    let fake = FakeAudioInputMonitor()
    controller.audioInputMonitor = fake
    controller.stopAudioInputMonitoring()

    XCTAssertEqual(fake.stopCalls, 1)
    XCTAssertFalse(fake.isMonitoring)
    XCTAssertEqual(AudioInputMonitor.shared.isMonitoring, before)
  }
}

/// Popover-specific channel entries: `updateThemeMode` and `updateLiveLevel`
/// from Dart into the popover, and the brand-row gear's `openSettings` back to
/// Dart. Every test owns a dedicated `MenuBarController` installed through
/// `installForTesting()`, so the host app's shared controller, status item and
/// HAL probe are never touched.
final class MenuBarChannelTests: XCTestCase {
  private var controller: MenuBarController!
  private var hostWindow: NSWindow!
  private var hostButton: NSButton!
  private var mainWindow: NSWindow?

  override func setUpWithError() throws {
    try super.setUpWithError()
    controller = MenuBarController()
    controller.installForTesting()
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
    if let popover = controller?.popoverControllerForTesting, popover.isShown {
      popover.close(animated: false)
    }
    mainWindow?.orderOut(nil)
    controller?.setMainWindowForTesting(nil)
    controller?.uninstallForTesting()
    controller = nil
    mainWindow = nil
    hostWindow?.orderOut(nil)
    hostWindow = nil
    hostButton = nil
    try super.tearDownWithError()
  }

  // MARK: - Helpers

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

  private func prepareHostAnchor() {
    hostWindow.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    _ = spinRunLoop(until: { NSApp.isActive }, timeout: 1)
    hostWindow.makeKey()
  }

  private func makePopover() throws -> MenuBarPopoverController {
    try XCTUnwrap(controller.popoverControllerForTesting)
  }

  private func callThemeMode(_ arguments: Any?) -> (count: Int, value: Any?) {
    var count = 0
    var value: Any?
    controller.handleThemeModeCall(arguments: arguments) { result in
      count += 1
      value = result
    }
    return (count, value)
  }

  private func callLiveLevel(_ arguments: Any?) -> (count: Int, value: Any?) {
    var count = 0
    var value: Any?
    controller.handleLiveLevelCall(arguments: arguments) { result in
      count += 1
      value = result
    }
    return (count, value)
  }

  private func assertBadArgs(
    _ reply: (count: Int, value: Any?),
    _ label: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertEqual(
      reply.count,
      1,
      "\(label): result must be called once",
      file: file,
      line: line
    )
    guard let error = reply.value as? FlutterError else {
      XCTFail(
        "\(label): expected a FlutterError, got "
          + "\(String(describing: reply.value))",
        file: file,
        line: line
      )
      return
    }
    XCTAssertEqual(error.code, "bad_args", label, file: file, line: line)
    XCTAssertTrue(
      error.details == nil || error.details is NSNull,
      "\(label): bad_args carries no details",
      file: file,
      line: line
    )
  }

  // MARK: - updateThemeMode

  func testThemeModeCallAcceptsTheThreeModesWithoutRemeasuring() throws {
    let popover = try makePopover()
    let contextBefore = popover.contextForTesting
    let measuresBefore = popover.layoutMeasureCountForTesting
    XCTAssertEqual(popover.themeMode, .system)

    let cases: [
      (raw: String, mode: MenuBarThemeMode, appearance: NSAppearance.Name?)
    ] = [
      ("light", .light, .aqua),
      ("dark", .dark, .darkAqua),
      ("system", .system, nil),
    ]
    for entry in cases {
      let reply = callThemeMode(entry.raw)
      XCTAssertEqual(reply.count, 1, entry.raw)
      XCTAssertNil(reply.value, entry.raw)
      XCTAssertEqual(popover.themeMode, entry.mode, entry.raw)
      XCTAssertEqual(
        popover.popover.appearance?.name,
        entry.appearance,
        entry.raw
      )
      XCTAssertEqual(
        popover.layoutMeasureCountForTesting,
        measuresBefore,
        "\(entry.raw): theme changes never re-measure the panel"
      )
      XCTAssertEqual(popover.contextForTesting, contextBefore, entry.raw)
    }
    XCTAssertEqual(controller.invokedMethodsForTesting, [])
  }

  func testThemeModeCallRejectsUnknownAndMalformedValuesWithBadArgs() throws {
    let popover = try makePopover()
    XCTAssertNil(callThemeMode("light").value)
    let measuresBefore = popover.layoutMeasureCountForTesting

    let malformed: [(String, Any?)] = [
      ("unknown mode", "auto"),
      ("empty string", ""),
      ("uppercase mode", "DARK"),
      ("padded mode", " dark "),
      ("number", NSNumber(value: 1)),
      ("boolean", NSNumber(value: true)),
      ("swift bool", true),
      ("dictionary", ["mode": "dark"] as [String: Any]),
      ("array", ["dark"]),
      ("nil", nil),
    ]
    for (label, arguments) in malformed {
      assertBadArgs(callThemeMode(arguments), label)
      XCTAssertEqual(
        popover.themeMode,
        .light,
        "\(label): an invalid mode leaves the applied theme untouched"
      )
      XCTAssertEqual(popover.popover.appearance?.name, .aqua, label)
      XCTAssertEqual(
        popover.layoutMeasureCountForTesting,
        measuresBefore,
        label
      )
    }
    XCTAssertEqual(controller.invokedMethodsForTesting, [])
  }

  // MARK: - updateLiveLevel

  func testLiveLevelCallForwardsNumbersAndClampsToTheMeterRange() throws {
    let popover = try makePopover()
    let history = popover.levelHistory
    history.publishes = true
    let contextBefore = popover.contextForTesting
    let measuresBefore = popover.layoutMeasureCountForTesting
    let widthBefore = popover.popover.contentSize.width
    let heightBefore = popover.popover.contentSize.height

    let cases: [(Double, Double)] = [
      (-20, -20),
      (-6.5, -6.5),
      (0, 0),
      (12, 0),
      (-120, MenuBarLevelHistory.floorDb),
    ]
    for (input, expected) in cases {
      let reply = callLiveLevel(NSNumber(value: input))
      XCTAssertEqual(reply.count, 1, "\(input)")
      XCTAssertNil(reply.value, "\(input)")
      XCTAssertEqual(history.samples.count, 24)
      XCTAssertEqual(
        history.samples.last ?? .nan,
        expected,
        accuracy: 0.0001,
        "\(input) dB must land at \(expected) dB"
      )
    }
    XCTAssertEqual(popover.contextForTesting, contextBefore)
    XCTAssertEqual(popover.layoutMeasureCountForTesting, measuresBefore)
    XCTAssertEqual(popover.popover.contentSize.width, widthBefore)
    XCTAssertEqual(popover.popover.contentSize.height, heightBefore)
    XCTAssertEqual(controller.invokedMethodsForTesting, [])
  }

  func testLiveLevelCallRejectsBooleansStringsAndNonFiniteNumbers() throws {
    let popover = try makePopover()
    let history = popover.levelHistory
    history.publishes = true
    XCTAssertNil(callLiveLevel(NSNumber(value: -30)).value)
    let samplesBefore = history.samples
    XCTAssertEqual(samplesBefore.last, -30)

    let malformed: [(String, Any?)] = [
      ("boolean true", NSNumber(value: true)),
      ("boolean false", NSNumber(value: false)),
      ("swift bool", true),
      ("string", "-20"),
      ("padded string", " -20 "),
      ("nil", nil),
      ("dictionary", ["rmsDb": -20.0] as [String: Any]),
      ("array", [-20.0]),
      ("nan", NSNumber(value: Double.nan)),
      ("positive infinity", NSNumber(value: Double.infinity)),
      ("negative infinity", NSNumber(value: -Double.infinity)),
      ("swift nan", Double.nan),
      ("swift infinity", Double.infinity),
    ]
    for (label, arguments) in malformed {
      assertBadArgs(callLiveLevel(arguments), label)
      XCTAssertEqual(
        history.samples,
        samplesBefore,
        "\(label): history must keep its previous samples"
      )
    }
    XCTAssertEqual(controller.invokedMethodsForTesting, [])
  }

  /// Both channel entries validate on the caller's thread, then apply and
  /// answer on the main thread; a background push must never touch the
  /// popover off the main thread.
  func testBackgroundThemeAndLevelCallsApplyAndReplyOnTheMainThread() throws {
    let popover = try makePopover()
    let history = popover.levelHistory
    history.publishes = true
    let done = expectation(description: "both background calls settled")
    done.expectedFulfillmentCount = 3

    DispatchQueue.global(qos: .userInitiated).async {
      self.controller.handleThemeModeCall(arguments: "dark") { value in
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertNil(value)
        XCTAssertEqual(popover.themeMode, .dark)
        done.fulfill()
      }
      self.controller.handleLiveLevelCall(arguments: NSNumber(value: -33)) {
        value in
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertNil(value)
        XCTAssertEqual(history.samples.last, -33)
        done.fulfill()
      }
    }
    DispatchQueue.main.async { done.fulfill() }
    wait(for: [done], timeout: 2)

    XCTAssertEqual(popover.themeMode, .dark)
    XCTAssertEqual(popover.popover.appearance?.name, .darkAqua)
    XCTAssertEqual(history.samples.last, -33)
  }

  // MARK: - openSettings

  /// The gear's action closes a shown popover without the close animation,
  /// records the outgoing `openSettings` method and brings the workbench
  /// window forward. The test-owned controller never installs a channel, so
  /// this is the channel-less path: the name is recorded before the channel
  /// guard and `invoke` still falls back to `showMainWindow()`.
  func testOpenSettingsClosesPopoverRecordsInvocationAndShowsWindowWithoutChannel() throws {
    XCTAssertFalse(
      controller.hasChannelForTesting,
      "a test-owned controller never installs the menubar channel"
    )
    XCTAssertEqual(controller.invokedMethodsForTesting, [])

    let popover = try makePopover()
    prepareHostAnchor()
    popover.toggleForTesting(relativeTo: hostButton, animated: false)
    XCTAssertTrue(popover.isShown, "the host-anchored popover should show")

    let window = NSWindow(
      contentRect: NSRect(x: 200, y: 200, width: 360, height: 240),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    mainWindow = window
    controller.setMainWindowForTesting(window)
    XCTAssertFalse(window.isVisible)

    controller.handlePopoverActionForTesting(.openSettings)

    XCTAssertFalse(popover.isShown, "openSettings must close the popover")
    XCTAssertEqual(controller.invokedMethodsForTesting, ["openSettings"])
    XCTAssertTrue(
      window.isVisible,
      "openSettings must bring the workbench window forward"
    )
  }
}
