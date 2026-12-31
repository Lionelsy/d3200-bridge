import Cocoa
import ObjectiveC
import SwiftUI
import XCTest
@testable import Soundcore_Manager

/// Pins the Linen Cobalt popover geometry: a 360 pt panel with a brand row, a
/// device row, an optional error banner, the live card and ops or stacked
/// action cards, the sound-field segmented control, the default-input row,
/// optional recent alerts and the pinned footer. The fitting height is
/// compared against `MenuBarPopoverMetrics.expectedHeight`, the single
/// arithmetic oracle.
final class MenuBarLayoutTests: XCTestCase {
  func testPopoverGeometryPinsThe360PointLayoutMetrics() {
    XCTAssertEqual(MenuBarPopoverMetrics.width, 360)
    XCTAssertEqual(MenuBarPopoverMetrics.minHeight, 200)
    XCTAssertEqual(MenuBarPopoverMetrics.maxHeight, 520)
    XCTAssertEqual(MenuBarPopoverMetrics.horizontalPadding, 19)
    XCTAssertEqual(MenuBarPopoverMetrics.topPadding, 16)
    XCTAssertEqual(MenuBarPopoverMetrics.bottomPadding, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.brandRowHeight, 28)
    XCTAssertEqual(MenuBarPopoverMetrics.deviceRowTopPadding, 15)
    XCTAssertEqual(MenuBarPopoverMetrics.deviceRowHeight, 18)
    XCTAssertEqual(MenuBarPopoverMetrics.deviceRowBottomPadding, 13)
    XCTAssertEqual(MenuBarPopoverMetrics.errorBannerPadding, 5)
    XCTAssertGreaterThan(MenuBarPopoverMetrics.errorLineHeight, 0)
    XCTAssertEqual(MenuBarPopoverMetrics.liveCardHeight, 90)
    XCTAssertEqual(MenuBarPopoverMetrics.liveCardRadius, 10)
    XCTAssertEqual(MenuBarPopoverMetrics.liveCardInset, 14)
    XCTAssertEqual(MenuBarPopoverMetrics.timerColumnWidth, 116)
    XCTAssertEqual(MenuBarPopoverMetrics.columnGap, 14)
    XCTAssertEqual(MenuBarPopoverMetrics.levelBarCount, 24)
    XCTAssertEqual(MenuBarPopoverMetrics.levelBarGap, 3)
    XCTAssertEqual(MenuBarPopoverMetrics.levelBarMinHeight, 3)
    XCTAssertEqual(MenuBarPopoverMetrics.levelPlotHeight, 56)
    XCTAssertEqual(MenuBarPopoverMetrics.opsMarginTop, 12)
    XCTAssertEqual(MenuBarPopoverMetrics.opsHeight, 34)
    XCTAssertEqual(MenuBarPopoverMetrics.opsGap, 10)
    XCTAssertEqual(MenuBarPopoverMetrics.buttonRadius, 7)
    XCTAssertEqual(MenuBarPopoverMetrics.actionRowHeight, 34)
    XCTAssertEqual(MenuBarPopoverMetrics.actionRowGap, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.sectionMarginTop, 16)
    XCTAssertEqual(MenuBarPopoverMetrics.sectionTitleHeight, 18)
    XCTAssertEqual(MenuBarPopoverMetrics.sectionTitleGap, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentHeight, 36)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentInset, 2)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentRadius, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentThumbHeight, 32)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentThumbRadius, 6)
    XCTAssertEqual(MenuBarPopoverMetrics.segmentAnimationDuration, 0.16)
    XCTAssertEqual(MenuBarPopoverMetrics.defaultInputMarginTop, 16)
    XCTAssertEqual(MenuBarPopoverMetrics.defaultInputRowHeight, 40)
    XCTAssertEqual(MenuBarPopoverMetrics.alertsMarginTop, 12)
    XCTAssertEqual(MenuBarPopoverMetrics.alertCaptionHeight, 16)
    XCTAssertEqual(MenuBarPopoverMetrics.alertRowHeight, 38)
    XCTAssertEqual(MenuBarPopoverMetrics.alertRowGap, 2)
    XCTAssertEqual(MenuBarPopoverMetrics.maxRecentAlerts, 5)
    XCTAssertEqual(MenuBarPopoverMetrics.contentBottomPadding, 12)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(MenuBarPopoverMetrics.footerRowHeight, 40)
    XCTAssertEqual(MenuBarPopoverMetrics.menuAnchorGap, 4)
    XCTAssertEqual(MenuBarPopoverDevice.maxCount, 8)
    XCTAssertEqual(MenuBarLevelHistory.count, 24)
    XCTAssertEqual(MenuBarPopoverMetrics.levelBarCount, MenuBarLevelHistory.count)
  }

  func testHorizontalPaddingLeavesA322PointContentWidth() {
    let contentWidth = MenuBarPopoverMetrics.width
      - 2 * MenuBarPopoverMetrics.horizontalPadding
    XCTAssertEqual(contentWidth, 322)
    XCTAssertGreaterThan(MenuBarPopoverMetrics.horizontalPadding, 0)
    XCTAssertLessThan(
      MenuBarPopoverMetrics.horizontalPadding,
      MenuBarPopoverMetrics.width / 2,
      "the inset must leave the content the majority of the panel"
    )
  }

  func testFittingHeightIsClampedTo200Through520() {
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 0), 200)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 199), 200)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 200), 200)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 320), 320)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 520), 520)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 800), 520)
  }

  func testContentSizeUsesTheFixedWidthAndSizedHeight() {
    let controller = MenuBarPopoverController()
    XCTAssertEqual(controller.popover.contentSize.width, 360)
    XCTAssertEqual(controller.popover.contentSize.width, MenuBarPopoverMetrics.width)
    XCTAssertGreaterThanOrEqual(
      controller.popover.contentSize.height,
      MenuBarPopoverMetrics.minHeight
    )
    XCTAssertLessThanOrEqual(
      controller.popover.contentSize.height,
      MenuBarPopoverMetrics.maxHeight
    )
  }

  // MARK: - Measured heights against the height oracle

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

  private func measuredContentSize(
    for context: MenuBarPopoverContext
  ) -> NSSize {
    let controller = MenuBarPopoverController()
    controller.update(context: context)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    return controller.popover.contentSize
  }

  private func measuredHeight(for context: MenuBarPopoverContext) -> CGFloat {
    measuredContentSize(for: context).height
  }

  private func alertPresentation(_ index: Int) -> MenuBarAlertPresentation {
    MenuBarAlertPresentation(
      id: UUID(),
      timeText: String(format: "10:0%d", index),
      title: "Alert \(index)",
      body: "Body \(index)"
    )
  }

  private func idleConnectedContext() -> MenuBarPopoverContext {
    MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      canStart: true
    )
  }

  func testIdlePanelHeightMatchesTheOracleAt320() {
    let context = idleConnectedContext()
    XCTAssertEqual(context.transportRowIDs, [.startRecording])
    XCTAssertFalse(context.showsLiveCard)
    XCTAssertEqual(context.recentAlerts.count, 0)
    XCTAssertNil(context.error)
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: context.showsLiveCard,
      rowCount: context.transportRowIDs.count,
      errorLines: 0,
      alertCount: context.recentAlerts.count
    )
    XCTAssertEqual(oracle, 320)
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
    XCTAssertEqual(size.height, 320, accuracy: 0.5)
    XCTAssertGreaterThanOrEqual(size.height, MenuBarPopoverMetrics.minHeight)
    XCTAssertLessThanOrEqual(size.height, MenuBarPopoverMetrics.maxHeight)
  }

  func testRecordingPanelHeightMatchesTheOracleAt422() {
    let context = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "Recording",
      status: "Recorded 01:23",
      canPause: true,
      canStop: true
    )
    XCTAssertTrue(context.showsLiveCard)
    XCTAssertEqual(context.transportRowIDs, [.stopRecording, .pauseRecording])
    XCTAssertEqual(context.elapsedClockText, "01:23")
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: context.showsLiveCard,
      rowCount: context.transportRowIDs.count,
      errorLines: 0,
      alertCount: context.recentAlerts.count
    )
    XCTAssertEqual(oracle, 422)
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
    XCTAssertEqual(size.height, 422, accuracy: 0.5)
  }

  func testPausedLiveCardUsesTheSameOracleAsRecording() {
    let context = MenuBarPopoverContext(
      connected: true,
      paused: true,
      stateLabel: "Paused",
      status: "Paused: recording kept on device",
      canStop: true
    )
    XCTAssertTrue(context.showsLiveCard)
    XCTAssertEqual(context.transportRowIDs, [.stopRecording, .resumeRecording])
    XCTAssertNil(context.elapsedClockText)
    XCTAssertEqual(context.displayStatus, "recording kept on device")
    let oracle = MenuBarPopoverMetrics.expectedHeight(isLive: true, rowCount: 2)
    XCTAssertEqual(oracle, 422)
    XCTAssertEqual(measuredHeight(for: context), oracle, accuracy: 0.5)
  }

  func testTwoStackedActionRowsMatchTheHeightOracle() {
    let context = MenuBarPopoverContext(
      bound: true,
      stateLabel: MenuBarFrozenLabels.takeStateUnknown
    )
    XCTAssertEqual(context.transportRowIDs, [.takeStateUnknown, .connectDevice])
    XCTAssertFalse(context.showsLiveCard)
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: context.transportRowIDs.count
    )
    XCTAssertEqual(oracle, 362)
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
    XCTAssertEqual(size.height, 362, accuracy: 0.5)
  }

  func testOneLineErrorBannerMatchesTheHeightOracle() {
    let context = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      error: "Connection failed",
      canStart: true
    )
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 1,
      alertCount: 0
    )
    XCTAssertEqual(
      oracle,
      320 + MenuBarPopoverMetrics.errorLineHeight
        + 2 * MenuBarPopoverMetrics.errorBannerPadding + 10,
      accuracy: 0.001
    )
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
  }

  func testTwoLineErrorBannerMatchesTheHeightOracle() {
    let context = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      error: "Connection failed\nCheck the device and try again",
      canStart: true
    )
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 2,
      alertCount: 0
    )
    XCTAssertEqual(
      oracle,
      320 + 2 * MenuBarPopoverMetrics.errorLineHeight
        + 2 * MenuBarPopoverMetrics.errorBannerPadding + 10,
      accuracy: 0.001
    )
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
  }

  func testErrorLineHeightIsPinnedToTheMeasuredBannerLine() {
    let idle = idleConnectedContext()
    let oneLine = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      error: "Connection failed",
      canStart: true
    )
    let delta = measuredHeight(for: oneLine) - measuredHeight(for: idle)
    let measuredLine = delta
      - 2 * MenuBarPopoverMetrics.errorBannerPadding - 10
    XCTAssertEqual(
      measuredLine,
      MenuBarPopoverMetrics.errorLineHeight,
      accuracy: 0.001,
      "the pinned line height must equal one live banner text line"
    )
    XCTAssertEqual(
      MenuBarPopoverMetrics.errorLineHeight,
      14,
      accuracy: 0.01,
      "one 11 pt banner text line measured on the live view"
    )
  }

  func testOneAlertPanelMatchesTheHeightOracle() {
    let context = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      canStart: true,
      recentAlerts: [alertPresentation(1)]
    )
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 0,
      alertCount: 1
    )
    XCTAssertEqual(oracle, 386)
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
    XCTAssertEqual(size.height, 386, accuracy: 0.5)
  }

  func testFiveAlertsClampToTheMaximumHeight() {
    let context = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected",
      canStart: true,
      recentAlerts: (1...5).map { alertPresentation($0) }
    )
    XCTAssertEqual(context.recentAlerts.count, 5)
    let unclamped = 320
      + MenuBarPopoverMetrics.alertsMarginTop
      + MenuBarPopoverMetrics.alertCaptionHeight
      + 5 * MenuBarPopoverMetrics.alertRowHeight
      + 4 * MenuBarPopoverMetrics.alertRowGap
    XCTAssertEqual(unclamped, 546)
    let oracle = MenuBarPopoverMetrics.expectedHeight(
      isLive: false,
      rowCount: 1,
      errorLines: 0,
      alertCount: 5
    )
    XCTAssertEqual(oracle, 520)
    XCTAssertEqual(oracle, MenuBarPopoverMetrics.maxHeight)
    let size = measuredContentSize(for: context)
    XCTAssertEqual(size.width, 360)
    XCTAssertEqual(size.height, 520, accuracy: 0.5)
    XCTAssertEqual(size.height, oracle, accuracy: 0.5)
  }

  func testExpectedHeightMatchesTheBlockArithmetic() {
    typealias M = MenuBarPopoverMetrics
    let line = M.errorLineHeight
    XCTAssertEqual(M.expectedHeight(isLive: false, rowCount: 1), 320)
    XCTAssertEqual(M.expectedHeight(isLive: true, rowCount: 2), 422)
    XCTAssertEqual(M.expectedHeight(isLive: false, rowCount: 2), 362)
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, errorLines: 1),
      320 + line + 2 * M.errorBannerPadding + 10
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, errorLines: 2),
      320 + 2 * line + 2 * M.errorBannerPadding + 10
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, alertCount: 1),
      386
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, alertCount: 2),
      426
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, alertCount: 3),
      466
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, alertCount: 4),
      506
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, alertCount: 5),
      520
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: true, rowCount: 2, alertCount: 1),
      488
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: true, rowCount: 2, alertCount: 5),
      520
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1, errorLines: 2, alertCount: 1),
      min(320 + 2 * line + 2 * M.errorBannerPadding + 10 + 66, 520)
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 2)
        - M.expectedHeight(isLive: false, rowCount: 1),
      M.actionRowHeight + M.actionRowGap
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: true, rowCount: 2)
        - M.expectedHeight(isLive: false, rowCount: 1),
      M.liveCardHeight + M.opsMarginTop + M.opsHeight - M.actionRowHeight
    )
    XCTAssertEqual(M.expectedHeight(isLive: false, rowCount: 0), 286)
    for count in 0...8 {
      for live in [false, true] {
        let height = M.expectedHeight(
          isLive: live,
          rowCount: 1,
          errorLines: count % 3,
          alertCount: count
        )
        XCTAssertGreaterThanOrEqual(height, M.minHeight)
        XCTAssertLessThanOrEqual(height, M.maxHeight)
      }
    }
  }

  /// Read-only takes reuse the recording live card, so the panel keeps the 422
  /// height oracle in both languages and while paused. The live card's height
  /// is fixed, so this pins the height oracle only; that the longer
  /// device-button and unconfirmed sentences fit the fixed two-line status
  /// column is checked separately with the real system font in
  /// `testReadOnlyStatusCopyFitsTheTwoLineStatusColumn`.
  func testReadOnlyLiveCardsMatchTheOracleAt422() {
    let cases: [(name: String, context: MenuBarPopoverContext)] = [
      (
        "en recording device button",
        MenuBarPopoverContext(
          connected: true,
          recording: true,
          stateLabel: "Recording",
          status: "Device button · End on recorder",
          canPause: false,
          canResume: false,
          canStop: false
        )
      ),
      (
        "en recording unconfirmed",
        MenuBarPopoverContext(
          connected: true,
          recording: true,
          stateLabel: "Recording",
          status: "Unconfirmed · End on recorder",
          canPause: false,
          canResume: false,
          canStop: false
        )
      ),
      (
        "zh recording device button",
        MenuBarPopoverContext(
          connected: true,
          recording: true,
          stateLabel: "录音中",
          status: "设备按键发起，请在录音豆上按键结束",
          canPause: false,
          canResume: false,
          canStop: false
        )
      ),
      (
        "en paused device button",
        MenuBarPopoverContext(
          connected: true,
          paused: true,
          stateLabel: "Paused",
          status: "Device button · Use the recorder",
          canPause: false,
          canResume: false,
          canStop: false
        )
      ),
      (
        "zh paused device button",
        MenuBarPopoverContext(
          connected: true,
          paused: true,
          stateLabel: "已暂停",
          status: "设备按键发起，请在录音豆上继续或结束",
          canPause: false,
          canResume: false,
          canStop: false
        )
      ),
    ]
    for (name, context) in cases {
      XCTAssertTrue(context.showsLiveCard, name)
      XCTAssertEqual(
        context.transportRowIDs,
        context.recording
          ? [.stopRecording, .pauseRecording]
          : [.stopRecording, .resumeRecording],
        name
      )
      let oracle = MenuBarPopoverMetrics.expectedHeight(
        isLive: context.showsLiveCard,
        rowCount: context.transportRowIDs.count,
        errorLines: 0,
        alertCount: context.recentAlerts.count
      )
      XCTAssertEqual(oracle, 422, name)
      let size = measuredContentSize(for: context)
      XCTAssertEqual(size.width, 360, name)
      XCTAssertEqual(size.height, oracle, accuracy: 0.5, name)
      XCTAssertEqual(size.height, 422, accuracy: 0.5, name)
    }
  }

  /// The live card's status column is `timerColumnWidth` wide and shows the
  /// status in the 11 pt system font on at most two lines. This measures the
  /// six read-only status strings (Chinese and English) with that font, so a
  /// longer sentence that needs a third line fails here even though the panel
  /// height oracle cannot see it.
  func testReadOnlyStatusCopyFitsTheTwoLineStatusColumn() {
    let strings: [(name: String, text: String)] = [
      ("zh device button", "设备按键发起，请在录音豆上按键结束"),
      ("zh device button paused", "设备按键发起，请在录音豆上继续或结束"),
      ("zh unconfirmed", "录音状态待确认，请在录音豆上按键结束"),
      ("en device button", "Device button · End on recorder"),
      ("en device button paused", "Device button · Use the recorder"),
      ("en unconfirmed", "Unconfirmed · End on recorder"),
    ]
    let width = MenuBarPopoverMetrics.timerColumnWidth
    XCTAssertEqual(width, 116)
    let font = NSFont.systemFont(ofSize: 11)
    let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
    XCTAssertGreaterThan(lineHeight, 0, "the system font has a line height")
    for (name, text) in strings {
      let height = (text as NSString).boundingRect(
        with: NSSize(
          width: CGFloat(width),
          height: CGFloat.greatestFiniteMagnitude
        ),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font]
      ).height
      XCTAssertGreaterThan(height, 0, name)
      XCTAssertLessThanOrEqual(
        height,
        2 * lineHeight,
        "\(name) needs more than two lines in the \(width) pt status column"
      )
    }
  }

  // MARK: - Pure helper geometry

  func testSegmentThumbOffsetsSplitTheTrackIntoFourEqualSlots() {
    let width = MenuBarPopoverMetrics.width
      - 2 * MenuBarPopoverMetrics.horizontalPadding
    let inset = MenuBarPopoverMetrics.segmentInset
    XCTAssertEqual(width, 322)
    XCTAssertEqual(inset, 2)
    let offsets = (0..<4).map {
      MenuBarSegmentMetrics.thumbOffset(
        index: $0,
        count: 4,
        width: width,
        inset: inset
      )
    }
    XCTAssertEqual(offsets, [2, 81.5, 161, 240.5])
    let slot = (width - 2 * inset) / 4
    XCTAssertEqual(slot, 79.5)
    for (index, offset) in offsets.enumerated() {
      XCTAssertEqual(offset, inset + CGFloat(index) * slot, accuracy: 0.001)
    }
    XCTAssertEqual(offsets.first, inset)
    XCTAssertEqual(offsets.last! + slot + inset, width, accuracy: 0.001)
    XCTAssertEqual(
      MenuBarSegmentMetrics.thumbOffset(
        index: 0,
        count: 0,
        width: width,
        inset: inset
      ),
      inset
    )
  }

  func testLevelBarHeightRampsFromTheFloorToTheFullPlot() {
    typealias M = MenuBarPopoverMetrics
    XCTAssertEqual(MenuBarLevelBarMetrics.height(db: -96), 3)
    XCTAssertEqual(MenuBarLevelBarMetrics.height(db: -96), M.levelBarMinHeight)
    XCTAssertEqual(MenuBarLevelBarMetrics.height(db: -60), M.levelBarMinHeight)
    XCTAssertEqual(MenuBarLevelBarMetrics.height(db: -6), M.levelPlotHeight)
    XCTAssertEqual(MenuBarLevelBarMetrics.height(db: 0), M.levelPlotHeight)
    let ramp = [-60.0, -50, -40, -30, -20, -10, -6].map {
      MenuBarLevelBarMetrics.height(db: $0)
    }
    for (lower, upper) in zip(ramp, ramp.dropFirst()) {
      XCTAssertLessThanOrEqual(lower, upper, "the bar height must be monotonic")
    }
    XCTAssertLessThan(ramp.first!, ramp.last!)
    XCTAssertLessThanOrEqual(
      MenuBarLevelBarMetrics.height(db: -121),
      M.levelBarMinHeight
    )
    XCTAssertGreaterThanOrEqual(
      MenuBarLevelBarMetrics.height(db: 6),
      M.levelPlotHeight
    )
    XCTAssertEqual(
      MenuBarLevelBarMetrics.height(db: -40),
      M.levelPlotHeight * CGFloat(20.0 / 54.0),
      accuracy: 0.001
    )
    XCTAssertEqual(
      MenuBarLevelBarMetrics.height(db: -10),
      M.levelPlotHeight * CGFloat(50.0 / 54.0),
      accuracy: 0.001
    )
  }

  func testLevelBarOpacityHighlightsTheNewestThreeBarsAndDimsWhenPaused() {
    let count = MenuBarPopoverMetrics.levelBarCount
    XCTAssertEqual(count, 24)
    let playing = (0..<count).map {
      MenuBarLevelBarMetrics.opacity(index: $0, paused: false)
    }
    XCTAssertEqual(Array(playing.prefix(21)), [Double](repeating: 0.42, count: 21))
    XCTAssertEqual(Array(playing.suffix(3)), [1.0, 1.0, 1.0])
    for index in 0..<count {
      XCTAssertEqual(
        MenuBarLevelBarMetrics.opacity(index: index, paused: true),
        0.55,
        "a paused take dims the whole plot"
      )
    }
  }

  // MARK: - Row order, rules and height

  /// The row-ID order decides the height: a one-row non-live state uses a
  /// 34 pt action card, a two-row non-live state adds a 34 pt card plus the
  /// 8 pt gap, and a live state uses the 90 + 12 + 34 live block. Each case is
  /// pinned against `expectedHeight`.
  func testTransportRowCountDrivesTheHeightThroughTheOracle() {
    let cases: [(
      name: String,
      context: MenuBarPopoverContext,
      rows: [MenuBarTransportRowID],
      isLive: Bool,
      height: CGFloat
    )] = [
      ("idle unbound", MenuBarPopoverContext(), [.scan], false, 320),
      (
        "scanning",
        MenuBarPopoverContext(scanning: true),
        [.stopScan],
        false,
        320
      ),
      (
        "connected idle",
        MenuBarPopoverContext(connected: true),
        [.startRecording],
        false,
        320
      ),
      (
        "queued start",
        MenuBarPopoverContext(
          connected: true,
          stateLabel: "Saving previous...",
          canStop: true
        ),
        [.cancelQueuedStart],
        false,
        320
      ),
      (
        "busy",
        MenuBarPopoverContext(connected: true, busy: true),
        [.wait],
        false,
        320
      ),
      (
        "recording",
        MenuBarPopoverContext(recording: true),
        [.stopRecording, .pauseRecording],
        true,
        422
      ),
      (
        "paused connected",
        MenuBarPopoverContext(connected: true, paused: true),
        [.stopRecording, .resumeRecording],
        true,
        422
      ),
      (
        "paused offline",
        MenuBarPopoverContext(paused: true),
        [.stopRecording, .connectDevice],
        true,
        422
      ),
      (
        "unknown offline bound",
        MenuBarPopoverContext(
          bound: true,
          stateLabel: MenuBarFrozenLabels.takeStateUnknown
        ),
        [.takeStateUnknown, .connectDevice],
        false,
        362
      ),
    ]
    for entry in cases {
      XCTAssertEqual(
        entry.context.transportRowIDs,
        entry.rows,
        "\(entry.name) must keep the stop-first row order"
      )
      let rowCount = entry.rows.count
      XCTAssertGreaterThanOrEqual(rowCount, 1, entry.name)
      XCTAssertLessThanOrEqual(
        rowCount,
        2,
        "\(entry.name): at most primary + secondary"
      )
      XCTAssertEqual(entry.context.showsLiveCard, entry.isLive, entry.name)
      let oracle = MenuBarPopoverMetrics.expectedHeight(
        isLive: entry.isLive,
        rowCount: rowCount
      )
      XCTAssertEqual(oracle, entry.height, "\(entry.name) must use the oracle")
      XCTAssertEqual(
        MenuBarPopoverController.clampedHeight(fitting: oracle),
        oracle,
        "\(entry.name) must not be clamped"
      )
      XCTAssertGreaterThanOrEqual(oracle, MenuBarPopoverMetrics.minHeight)
      XCTAssertLessThanOrEqual(oracle, MenuBarPopoverMetrics.maxHeight)
    }
    XCTAssertEqual(
      MenuBarPopoverMetrics.expectedHeight(isLive: false, rowCount: 2)
        - MenuBarPopoverMetrics.expectedHeight(isLive: false, rowCount: 1),
      MenuBarPopoverMetrics.actionRowHeight + MenuBarPopoverMetrics.actionRowGap,
      "each extra stacked action card adds 34 pt plus the 8 pt gap"
    )
  }

  func testSectionAndDefaultInputRowsKeepTheirFixedHeights() {
    typealias M = MenuBarPopoverMetrics
    let section = M.sectionMarginTop + M.sectionTitleHeight + M.sectionTitleGap
      + M.segmentHeight
    XCTAssertEqual(section, 78)
    let defaultInput = M.defaultInputMarginTop + M.separatorHeight
      + M.defaultInputRowHeight
    XCTAssertEqual(defaultInput, 57)
    let footer = M.separatorHeight + M.footerRowHeight
    XCTAssertEqual(footer, 41)
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 1),
      M.topPadding + M.brandRowHeight + M.deviceRowTopPadding
        + M.deviceRowHeight + M.deviceRowBottomPadding
        + M.actionRowHeight + section + defaultInput
        + M.contentBottomPadding + footer + M.bottomPadding
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: true, rowCount: 2) - 320,
      M.liveCardHeight + M.opsMarginTop + M.opsHeight - M.actionRowHeight
    )
    XCTAssertEqual(
      M.expectedHeight(isLive: false, rowCount: 2) - 320,
      M.actionRowHeight + M.actionRowGap
    )
  }

  func testRecentAlertsAddTheirOracleHeightAndClampAtTheCeiling() {
    typealias M = MenuBarPopoverMetrics
    func height(_ alertCount: Int) -> CGFloat {
      M.expectedHeight(
        isLive: false,
        rowCount: 1,
        errorLines: 0,
        alertCount: alertCount
      )
    }
    XCTAssertEqual(height(1), 386)
    XCTAssertEqual(height(2), 426)
    XCTAssertEqual(height(3), 466)
    XCTAssertEqual(height(4), 506)
    XCTAssertEqual(height(5), 520)
    XCTAssertEqual(
      height(1) - 320,
      M.alertsMarginTop + M.alertCaptionHeight + M.alertRowHeight,
      "one alert adds the 12 pt margin, 16 pt caption and 38 pt row"
    )
    XCTAssertEqual(
      height(2) - height(1),
      M.alertRowHeight + M.alertRowGap,
      "each further alert adds a 38 pt row plus the 2 pt gap"
    )
    XCTAssertEqual(320 + 66 + 4 * 40, 546, "the raw five-alert height")
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 546), 520)
    XCTAssertEqual(MenuBarPopoverMetrics.maxRecentAlerts, 5)
  }

  /// The footer menu opens `menuAnchorGap` below the anchor row; the footer
  /// rule is one `separatorHeight` tall above the 40 pt link row.
  func testFooterAnchorAndRulesKeepTheirPinnedGeometry() throws {
    XCTAssertEqual(MenuBarPopoverMetrics.menuAnchorGap, 4)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(
      MenuBarPopoverMetrics.separatorHeight + MenuBarPopoverMetrics.footerRowHeight,
      41,
      "footer chrome is a 1 pt rule plus the 40 pt link row"
    )

    let anchor = MenuBarMenuAnchor()
    let host = NSHostingView(rootView: MenuBarMenuAnchorView(anchor: anchor))
    host.frame = NSRect(x: 0, y: 0, width: 88, height: 18)
    host.layoutSubtreeIfNeeded()
    addTeardownBlock {
      host.removeFromSuperview()
    }
    let view = try XCTUnwrap(anchor.view)
    XCTAssertTrue(
      view.isFlipped,
      "the anchor must share the SwiftUI row's top-left coordinate system"
    )
    let bottomEdge = view.bounds.maxY
    XCTAssertEqual(bottomEdge, view.bounds.height)
    let menuOrigin = bottomEdge + MenuBarPopoverMetrics.menuAnchorGap
    XCTAssertEqual(
      menuOrigin,
      view.bounds.height + 4,
      "the menu must open 4 pt below the row's bottom edge"
    )
    XCTAssertFalse(
      view.bounds.contains(NSPoint(x: view.bounds.minX, y: menuOrigin)),
      "the pop-up point must be outside the row"
    )
  }

  // MARK: - Accessibility tree

  private struct AccessibilityNode {
    let identifier: String
    let role: String?
    let label: String?
    let selected: Bool
    let children: [AccessibilityNode]

    var descendants: [AccessibilityNode] {
      [self] + children.flatMap(\.descendants)
    }
  }

  private func accessibilityValue(_ element: Any, key: String) -> Any? {
    guard let object = element as? NSObject,
          object.responds(to: NSSelectorFromString(key)) else {
      return nil
    }
    return object.value(forKey: key)
  }

  private func accessibilityChildren(of element: Any) -> [Any] {
    let selector = NSSelectorFromString("accessibilityChildren")
    guard let object = element as? NSObject,
          object.responds(to: selector) else {
      return []
    }
    return (object.perform(selector)?.takeUnretainedValue() as? [Any]) ?? []
  }

  private func accessibilitySnapshot(
    of element: Any,
    depth: Int = 0
  ) -> AccessibilityNode {
    let identifier =
      (accessibilityValue(element, key: "accessibilityIdentifier") as? String)
      ?? ""
    let role = accessibilityValue(element, key: "accessibilityRole")
      .map { String(describing: $0) }
    let rawLabel = accessibilityValue(element, key: "accessibilityLabel")
    let label = (rawLabel as? String)
      ?? (rawLabel as? NSAttributedString)?.string
    let selected = (accessibilityValue(
      element,
      key: "isAccessibilitySelected"
    ) as? NSNumber)?.boolValue ?? false
    let children = depth < 20
      ? accessibilityChildren(of: element).map {
        accessibilitySnapshot(of: $0, depth: depth + 1)
      }
      : []
    return AccessibilityNode(
      identifier: identifier,
      role: role,
      label: label,
      selected: selected,
      children: children
    )
  }

  /// Session lock key read from `CGSessionCopyCurrentDictionary()`; the
  /// dictionary only carries `CGSSessionScreenIsLocked` while the screen is
  /// locked.
  private static let sessionScreenIsLockedKey = "CGSSessionScreenIsLocked"

  /// Names the display and session state when the accessibility tree stays
  /// empty, so a sleeping display or a locked session is not mistaken for a
  /// broken view. The session dictionary itself may be absent.
  private func accessibilityEnvironmentMessage() -> String {
    let displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let lockState: String
    if let session {
      if let locked = session[Self.sessionScreenIsLockedKey] as? Bool {
        lockState = locked ? "true (locked)" : "false"
      } else {
        lockState = "absent (session dictionary present)"
      }
    } else {
      lockState = "unknown (CGSessionCopyCurrentDictionary returned nil)"
    }
    return "CGDisplayIsAsleep(CGMainDisplayID()) = \(displayAsleep); "
      + "kCGSessionScreenIsLocked (CGSSessionScreenIsLocked) = \(lockState). "
      + "These tests need an awake, unlocked display; wake it and rerun."
  }

  /// Hosts the controller's popover view in an off-screen window so SwiftUI
  /// builds its AppKit accessibility tree, then walks it.
  private func hostedAccessibilitySnapshot(
    for context: MenuBarPopoverContext
  ) -> AccessibilityNode {
    let controller = MenuBarPopoverController()
    controller.update(context: context)
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    guard let host = controller.popover.contentViewController?.view else {
      XCTFail("the popover hosting view must exist")
      return AccessibilityNode(
        identifier: "",
        role: nil,
        label: nil,
        selected: false,
        children: []
      )
    }
    host.frame = NSRect(
      x: 0,
      y: 0,
      width: MenuBarPopoverMetrics.width,
      height: MenuBarPopoverMetrics.maxHeight
    )
    let window = NSWindow(
      contentRect: host.frame,
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: 40, y: 40))
    window.orderFrontRegardless()
    NSApp.activate(ignoringOtherApps: true)
    host.layoutSubtreeIfNeeded()
    addTeardownBlock {
      window.orderOut(nil)
      window.contentView = nil
      _ = controller
    }
    // SwiftUI builds this tree asynchronously, and the first accessibility
    // query in a fresh test host can observe it half-built. Poll until two
    // consecutive snapshots agree and expose a rooted popover (up to 3 s).
    var snapshot = accessibilitySnapshot(of: host)
    var previousIDs: Set<String> = []
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
      let ids = identifierSets(in: snapshot)
      let root = node(withIdentifier: "menubar.popover", in: snapshot)
      if ids == previousIDs, let root, !root.children.isEmpty {
        break
      }
      previousIDs = ids
      window.orderFrontRegardless()
      host.layoutSubtreeIfNeeded()
      _ = spinRunLoop(until: { false }, timeout: 0.05)
      snapshot = accessibilitySnapshot(of: host)
    }
    if identifierSets(in: snapshot).isEmpty {
      XCTFail(
        "the accessibility tree stayed empty after polling; "
          + accessibilityEnvironmentMessage()
      )
    }
    return snapshot
  }

  private func identifierCounts(
    in snapshot: AccessibilityNode
  ) -> [String: Int] {
    var counts: [String: Int] = [:]
    for node in snapshot.descendants where !node.identifier.isEmpty {
      counts[node.identifier, default: 0] += 1
    }
    return counts
  }

  private func identifierSets(
    in snapshot: AccessibilityNode
  ) -> Set<String> {
    Set(snapshot.descendants.map(\.identifier).filter { !$0.isEmpty })
  }

  private func node(
    withIdentifier identifier: String,
    in snapshot: AccessibilityNode
  ) -> AccessibilityNode? {
    snapshot.descendants.first { $0.identifier == identifier }
  }

  private func idleAccessibilityContext() -> MenuBarPopoverContext {
    MenuBarPopoverContext(
      connected: true,
      deviceName: "soundcore Work",
      micBattery: 82,
      boxBattery: 60,
      audioProfile: "shirt",
      stateLabel: "Connected",
      error: "Connection failed",
      canStart: true,
      defaultInputState: .isDefault,
      recentAlerts: [alertPresentation(1)]
    )
  }

  func testPopoverHostingViewReceivesTheControllerLevelHistory() {
    let controller = MenuBarPopoverController()
    let hosting = controller.popover.contentViewController
      as? PopoverHostingController
    XCTAssertNotNil(hosting)
    XCTAssertTrue(hosting?.rootView.levelHistory === controller.levelHistory)
  }

  func testAccessibilityTreeExposesEveryPopoverIdentifierOnce() {
    let snapshot = hostedAccessibilitySnapshot(
      for: idleAccessibilityContext()
    )
    let counts = identifierCounts(in: snapshot)
    let expected = [
      "menubar.popover",
      "menubar.popover.header",
      "menubar.popover.settings",
      "menubar.popover.error",
      "menubar.popover.transport.primary",
      "menubar.popover.profile",
      "menubar.popover.profile.far",
      "menubar.popover.profile.shirt",
      "menubar.popover.profile.close",
      "menubar.popover.profile.off",
      "menubar.popover.defaultInput",
      "menubar.popover.alerts",
      "menubar.popover.workbench",
      "menubar.popover.more",
    ]
    for identifier in expected {
      XCTAssertEqual(counts[identifier], 1, identifier)
    }
    XCTAssertNil(counts["menubar.popover.liveCard"])
    XCTAssertNil(counts["menubar.popover.level"])
    XCTAssertNil(counts["menubar.popover.transport.secondary"])
    XCTAssertEqual(
      Set(counts.keys),
      Set(expected),
      "the tree must not invent extra identifiers"
    )
    XCTAssertEqual(
      node(withIdentifier: "menubar.popover.settings", in: snapshot)?.label,
      MenuBarStrings.zh.showMainWindow,
      "the gear exposes the showMainWindow copy as its accessibility label"
    )
  }

  func testAccessibilityTreeShowsLiveCardAndLevelOnlyInLiveStates() {
    let idle = hostedAccessibilitySnapshot(for: idleAccessibilityContext())
    let idleCounts = identifierCounts(in: idle)
    XCTAssertNil(idleCounts["menubar.popover.liveCard"])
    XCTAssertNil(idleCounts["menubar.popover.level"])
    XCTAssertNil(idleCounts["menubar.popover.transport.secondary"])
    XCTAssertEqual(idleCounts["menubar.popover.settings"], 1)

    let recordingContext = MenuBarPopoverContext(
      connected: true,
      recording: true,
      deviceName: "soundcore Work",
      micBattery: 82,
      boxBattery: 60,
      audioProfile: "shirt",
      stateLabel: "Recording",
      status: "Recorded 01:23",
      canPause: true,
      canStop: true,
      defaultInputState: .isDefault
    )
    let recording = hostedAccessibilitySnapshot(for: recordingContext)
    let recordingCounts = identifierCounts(in: recording)
    XCTAssertEqual(recordingCounts["menubar.popover.settings"], 1)
    XCTAssertEqual(recordingCounts["menubar.popover.liveCard"], 1)
    XCTAssertEqual(recordingCounts["menubar.popover.level"], 1)
    XCTAssertEqual(recordingCounts["menubar.popover.transport.primary"], 1)
    XCTAssertEqual(recordingCounts["menubar.popover.transport.secondary"], 1)
    XCTAssertNil(recordingCounts["menubar.popover.error"])
    XCTAssertNil(recordingCounts["menubar.popover.alerts"])
    let liveCard = node(
      withIdentifier: "menubar.popover.liveCard",
      in: recording
    )
    XCTAssertNotNil(liveCard)
    let liveCardChildren = (liveCard?.children ?? []).flatMap(\.descendants)
    XCTAssertEqual(
      Set(liveCardChildren.map(\.identifier).filter { !$0.isEmpty }),
      ["menubar.popover.level"],
      "the live card holds the level plot"
    )

    let pausedContext = MenuBarPopoverContext(
      connected: true,
      paused: true,
      deviceName: "soundcore Work",
      audioProfile: "shirt",
      stateLabel: "Paused",
      status: "Paused: recording kept on device",
      canStop: true,
      defaultInputState: .isDefault
    )
    let paused = hostedAccessibilitySnapshot(for: pausedContext)
    let pausedCounts = identifierCounts(in: paused)
    XCTAssertEqual(pausedCounts["menubar.popover.settings"], 1)
    XCTAssertEqual(pausedCounts["menubar.popover.liveCard"], 1)
    XCTAssertEqual(pausedCounts["menubar.popover.level"], 1)
    XCTAssertEqual(pausedCounts["menubar.popover.transport.primary"], 1)
    XCTAssertEqual(pausedCounts["menubar.popover.transport.secondary"], 1)
  }

  func testAccessibilityTreeMarksOnlyTheCurrentProfileButtonSelected() {
    let selectedContext = MenuBarPopoverContext(
      connected: true,
      audioProfile: "close",
      stateLabel: "Connected",
      canStart: true
    )
    let selectedSnapshot = hostedAccessibilitySnapshot(for: selectedContext)
    for id in ["far", "shirt", "close", "off"] {
      let profileNode = node(
        withIdentifier: "menubar.popover.profile." + id,
        in: selectedSnapshot
      )
      XCTAssertNotNil(profileNode, id)
      XCTAssertEqual(
        profileNode?.selected,
        id == "close",
        "only the current profile button carries the selected trait"
      )
    }

    let unknownContext = MenuBarPopoverContext(
      connected: true,
      audioProfile: "bogus",
      stateLabel: "Connected",
      canStart: true
    )
    let unknownSnapshot = hostedAccessibilitySnapshot(for: unknownContext)
    for id in ["far", "shirt", "close", "off"] {
      XCTAssertEqual(
        node(
          withIdentifier: "menubar.popover.profile." + id,
          in: unknownSnapshot
        )?.selected,
        false,
        "an unknown profile selects no button"
      )
    }
  }

  func testAccessibilityTreeFooterContainsOnlyMoreAndWorkbench() throws {
    let snapshot = hostedAccessibilitySnapshot(
      for: idleAccessibilityContext()
    )
    let popoverNode = node(withIdentifier: "menubar.popover", in: snapshot)
    XCTAssertNotNil(popoverNode)
    let footerCandidates = (popoverNode?.children ?? []).filter { child in
      let ids = identifierSets(in: child)
      return ids.contains("menubar.popover.more")
        || ids.contains("menubar.popover.workbench")
    }
    XCTAssertEqual(
      footerCandidates.count,
      1,
      "the two footer links share one pinned container"
    )
    let footer = footerCandidates.first
    XCTAssertEqual(
      footer.map(identifierSets) ?? [],
      ["menubar.popover.more", "menubar.popover.workbench"]
    )
    XCTAssertEqual(footer?.children.count, 2)
    XCTAssertEqual(
      Set(footer?.children.map(\.identifier) ?? []),
      ["menubar.popover.more", "menubar.popover.workbench"]
    )
    let scrollAreas = snapshot.descendants.filter { $0.role == "AXScrollArea" }
    XCTAssertEqual(scrollAreas.count, 1)
    let scrollArea = try XCTUnwrap(
      scrollAreas.first,
      "expected a single scroll area in the popover accessibility tree"
    )
    XCTAssertTrue(
      identifierSets(in: scrollArea)
        .isDisjoint(with: ["menubar.popover.more", "menubar.popover.workbench"]),
      "the footer links are pinned outside the scroll view"
    )
  }

  /// Walks the AppKit accessibility tree of `element` and returns the raw
  /// element carrying `identifier`.
  private func rawAccessibilityElement(
    withIdentifier identifier: String,
    in element: Any,
    depth: Int = 0
  ) -> Any? {
    if (accessibilityValue(element, key: "accessibilityIdentifier") as? String)
      == identifier {
      return element
    }
    guard depth < 20 else { return nil }
    for child in accessibilityChildren(of: element) {
      if let found = rawAccessibilityElement(
        withIdentifier: identifier,
        in: child,
        depth: depth + 1
      ) {
        return found
      }
    }
    return nil
  }

  /// Dispatches the AppKit event queue directly. The test host starts
  /// inactive and SwiftUI only builds its accessibility tree and accepts
  /// presses while the host is active and its window key.
  private func pumpApplicationEvents(for seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
      while let event = NSApp.nextEvent(
        matching: .any,
        until: Date(),
        inMode: .default,
        dequeue: true
      ) {
        NSApp.sendEvent(event)
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
  }

  /// Invokes the accessibility press action on a raw AppKit element.
  private func pressAccessibilityElement(_ element: Any) -> Bool {
    let object = element as AnyObject
    let selector = NSSelectorFromString("accessibilityPerformPress")
    guard object.responds(to: selector),
          let method = class_getMethodImplementation(
            type(of: object),
            selector
          ) else {
      return false
    }
    typealias PressIMP = @convention(c) (AnyObject, Selector) -> Bool
    let press = unsafeBitCast(method, to: PressIMP.self)
    return press(object, selector)
  }

  /// The brand-row gear carries the `openSettings` command: pressing the
  /// `menubar.popover.settings` button must dispatch `.openSettings` through
  /// the popover controller's `onAction`, never an empty closure.
  func testBrandRowGearButtonDispatchesOpenSettings() throws {
    let controller = MenuBarPopoverController()
    var actions: [MenuBarPopoverAction] = []
    controller.onAction = { actions.append($0) }
    controller.update(context: idleAccessibilityContext())
    controller.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    let host = try XCTUnwrap(
      controller.popover.contentViewController?.view,
      "the popover hosting view must exist"
    )
    host.frame = NSRect(
      x: 0,
      y: 0,
      width: MenuBarPopoverMetrics.width,
      height: MenuBarPopoverMetrics.maxHeight
    )
    let window = NSWindow(
      contentRect: host.frame,
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: 40, y: 40))
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    NSApp.activate()
    host.layoutSubtreeIfNeeded()
    addTeardownBlock {
      window.orderOut(nil)
      window.contentView = nil
      _ = controller
    }
    // The host starts inactive; pump the event queue so SwiftUI builds its
    // accessibility tree on these turns.
    pumpApplicationEvents(for: 0.5)

    var gear: Any?
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
      gear = rawAccessibilityElement(
        withIdentifier: "menubar.popover.settings",
        in: host
      )
      if gear != nil { break }
      window.orderFrontRegardless()
      host.layoutSubtreeIfNeeded()
      pumpApplicationEvents(for: 0.1)
    }
    let element = try XCTUnwrap(
      gear,
      "the brand-row gear must exist. " + accessibilityEnvironmentMessage()
    )

    XCTAssertTrue(
      pressAccessibilityElement(element),
      "the brand-row gear must accept the press action"
    )
    XCTAssertTrue(
      spinRunLoop(until: { !actions.isEmpty }, timeout: 1),
      "pressing the brand-row gear must dispatch a popover action"
    )
    XCTAssertEqual(
      actions,
      [.openSettings],
      "the brand-row gear sends the openSettings command"
    )
  }

  // MARK: - Semantic text contrast

  private struct RGBA {
    var red: CGFloat
    var green: CGFloat
    var blue: CGFloat
    var alpha: CGFloat
  }

  /// Resolves a dynamic `NSColor` against an explicit appearance. AppKit's
  /// semantic label colours only resolve while an appearance is the current
  /// drawing appearance, so the lookup happens inside that scope.
  private func resolvedColor(
    _ color: NSColor,
    in appearanceName: NSAppearance.Name,
    file: StaticString = #filePath,
    line: UInt = #line
  ) throws -> RGBA {
    let appearance = try XCTUnwrap(
      NSAppearance(named: appearanceName),
      "expected a named NSAppearance",
      file: file,
      line: line
    )
    var converted: NSColor?
    appearance.performAsCurrentDrawingAppearance {
      converted = color.usingColorSpace(.sRGB)
    }
    let srgb = try XCTUnwrap(
      converted,
      "colour must convert to sRGB",
      file: file,
      line: line
    )
    return RGBA(
      red: srgb.redComponent,
      green: srgb.greenComponent,
      blue: srgb.blueComponent,
      alpha: srgb.alphaComponent
    )
  }

  private func relativeLuminance(_ color: RGBA) -> Double {
    func linear(_ channel: CGFloat) -> Double {
      let value = Double(channel)
      return value <= 0.03928
        ? value / 12.92
        : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(color.red)
      + 0.7152 * linear(color.green)
      + 0.0722 * linear(color.blue)
  }

  private func composite(_ foreground: RGBA, over background: RGBA) -> RGBA {
    let alpha = foreground.alpha
    return RGBA(
      red: foreground.red * alpha + background.red * (1 - alpha),
      green: foreground.green * alpha + background.green * (1 - alpha),
      blue: foreground.blue * alpha + background.blue * (1 - alpha),
      alpha: 1
    )
  }

  /// WCAG 2.x contrast. Translucent foregrounds are composited over the
  /// opaque background first.
  private func contrastRatio(
    _ foreground: RGBA,
    on background: RGBA
  ) -> Double {
    let composited = composite(foreground, over: background)
    let foregroundLuminance = relativeLuminance(composited)
    let backgroundLuminance = relativeLuminance(background)
    return (max(foregroundLuminance, backgroundLuminance) + 0.05)
      / (min(foregroundLuminance, backgroundLuminance) + 0.05)
  }

  // MARK: - Linen Cobalt palette pins

  private struct PalettePin {
    let name: String
    let color: NSColor
    let light: RGBA
    let dark: RGBA
  }

  private struct ContrastPair {
    let foreground: (name: String, color: NSColor)
    let background: (name: String, color: NSColor)
  }

  private func hex(
    _ value: Int,
    alpha: CGFloat = 1
  ) -> RGBA {
    RGBA(
      red: CGFloat((value >> 16) & 0xFF) / 255,
      green: CGFloat((value >> 8) & 0xFF) / 255,
      blue: CGFloat(value & 0xFF) / 255,
      alpha: alpha
    )
  }

  private func pin(
    _ name: String,
    _ color: NSColor,
    light: Int,
    dark: Int,
    alpha: CGFloat = 1
  ) -> PalettePin {
    PalettePin(
      name: name,
      color: color,
      light: hex(light, alpha: alpha),
      dark: hex(dark, alpha: alpha)
    )
  }

  /// Every Linen Cobalt token, its `*Color` companion and the light/dark
  /// values pinned by the palette table. The ink-derived washes (`hover`,
  /// `textDisabled`, `divider`) reuse the ink RGB with their own alpha.
  private func palettePins() -> [PalettePin] {
    [
      pin(
        "popoverBackground",
        MenuBarPalette.popoverBackgroundColor,
        light: 0xF4ECE3,
        dark: 0x24211D
      ),
      pin(
        "cardSurface",
        MenuBarPalette.cardSurfaceColor,
        light: 0xF1E7DE,
        dark: 0x26231F
      ),
      pin(
        "raisedSurface",
        MenuBarPalette.raisedSurfaceColor,
        light: 0xE9DFD5,
        dark: 0x312D28
      ),
      pin(
        "track",
        MenuBarPalette.trackColor,
        light: 0xE6DBD0,
        dark: 0x191714
      ),
      pin(
        "thumb",
        MenuBarPalette.thumbColor,
        light: 0xFFFBF6,
        dark: 0x453F39
      ),
      pin(
        "line",
        MenuBarPalette.lineColor,
        light: 0xE2D7CB,
        dark: 0x3A352F
      ),
      pin(
        "ink",
        MenuBarPalette.inkColor,
        light: 0x1E1C19,
        dark: 0xF3EDE4
      ),
      pin(
        "body",
        MenuBarPalette.bodyColor,
        light: 0x3A3631,
        dark: 0xDDD6CC
      ),
      pin(
        "textSecondary",
        MenuBarPalette.textSecondaryColor,
        light: 0x595149,
        dark: 0xDDD6CC
      ),
      pin(
        "textMuted",
        MenuBarPalette.textMutedColor,
        light: 0x645C53,
        dark: 0xA39C92
      ),
      pin(
        "accent",
        MenuBarPalette.accentColor,
        light: 0x2E5AD8,
        dark: 0x86A4FF
      ),
      pin(
        "accentHover",
        MenuBarPalette.accentHoverColor,
        light: 0x254FC1,
        dark: 0xA2BAFF
      ),
      pin(
        "selected",
        MenuBarPalette.selectedColor,
        light: 0xDFE4F1,
        dark: 0x30394F
      ),
      pin(
        "record",
        MenuBarPalette.recordColor,
        light: 0xC54635,
        dark: 0xFF7060
      ),
      pin(
        "recordText",
        MenuBarPalette.recordTextColor,
        light: 0xB53729,
        dark: 0xFF8273
      ),
      pin(
        "recordTextOnThumb",
        MenuBarPalette.recordTextOnThumbColor,
        light: 0xB53729,
        dark: 0xFF9488
      ),
      pin(
        "success",
        MenuBarPalette.successColor,
        light: 0x23734B,
        dark: 0x75D4A2
      ),
      pin(
        "warningText",
        MenuBarPalette.warningTextColor,
        light: 0x8F5A12,
        dark: 0xFFC479
      ),
      PalettePin(
        name: "errorBannerFill",
        color: MenuBarPalette.errorBannerFillColor,
        light: hex(0x8F5A12, alpha: 0.06),
        dark: hex(0xFFC479, alpha: 0.14)
      ),
      pin(
        "onAccent",
        MenuBarPalette.onAccentColor,
        light: 0xFFFFFF,
        dark: 0x10182D
      ),
      pin(
        "hover",
        MenuBarPalette.hoverColor,
        light: 0x1E1C19,
        dark: 0xF3EDE4,
        alpha: 0.06
      ),
      pin(
        "textDisabled",
        MenuBarPalette.textDisabledColor,
        light: 0x1E1C19,
        dark: 0xF3EDE4,
        alpha: 0.38
      ),
      pin(
        "divider",
        MenuBarPalette.dividerColor,
        light: 0x1E1C19,
        dark: 0xF3EDE4,
        alpha: 0.21
      ),
    ]
  }

  /// The light Linen Cobalt tokens: paper, sand and well surfaces with the
  /// cobalt, vermilion and green accents. Each `*Color` companion resolves
  /// under the Aqua appearance.
  func testPopoverPalettePinsItsLightHexValues() throws {
    let pins = palettePins()
    XCTAssertEqual(pins.count, 23, "every Linen Cobalt token is pinned")
    XCTAssertEqual(Set(pins.map(\.name)).count, 23, "token names are unique")
    for pin in pins {
      let resolved = try resolvedColor(pin.color, in: .aqua)
      XCTAssertEqual(
        resolved.red,
        pin.light.red,
        accuracy: 0.5 / 255,
        "\(pin.name) light red"
      )
      XCTAssertEqual(
        resolved.green,
        pin.light.green,
        accuracy: 0.5 / 255,
        "\(pin.name) light green"
      )
      XCTAssertEqual(
        resolved.blue,
        pin.light.blue,
        accuracy: 0.5 / 255,
        "\(pin.name) light blue"
      )
      XCTAssertEqual(
        resolved.alpha,
        pin.light.alpha,
        accuracy: 0.001,
        "\(pin.name) light alpha"
      )
    }
  }

  /// The dark Linen Cobalt tokens keep the same roles with lifted accents and
  /// inverted ink. Each `*Color` companion resolves under Dark Aqua.
  func testPopoverPalettePinsItsDarkHexValues() throws {
    let pins = palettePins()
    XCTAssertEqual(pins.count, 23, "every Linen Cobalt token is pinned")
    for pin in pins {
      let resolved = try resolvedColor(pin.color, in: .darkAqua)
      XCTAssertEqual(
        resolved.red,
        pin.dark.red,
        accuracy: 0.5 / 255,
        "\(pin.name) dark red"
      )
      XCTAssertEqual(
        resolved.green,
        pin.dark.green,
        accuracy: 0.5 / 255,
        "\(pin.name) dark green"
      )
      XCTAssertEqual(
        resolved.blue,
        pin.dark.blue,
        accuracy: 0.5 / 255,
        "\(pin.name) dark blue"
      )
      XCTAssertEqual(
        resolved.alpha,
        pin.dark.alpha,
        accuracy: 0.001,
        "\(pin.name) dark alpha"
      )
    }
  }

  /// Every semantic text colour clears WCAG AA (4.5:1) on every surface the
  /// palette uses it on, in both appearances. The stop label on a `thumb`
  /// button uses `recordTextOnThumb`: the panel/card red `recordText`
  /// measures 4.30:1 on the dark thumb, which is why that dedicated token
  /// exists.
  func testSemanticTextMeetsWCAGAAOnEverySurfaceItIsUsedOn() throws {
    let panelText: [(name: String, color: NSColor)] = [
      ("ink", MenuBarPalette.inkColor),
      ("body", MenuBarPalette.bodyColor),
      ("textSecondary", MenuBarPalette.textSecondaryColor),
      ("textMuted", MenuBarPalette.textMutedColor),
      ("accent", MenuBarPalette.accentColor),
      ("accentHover", MenuBarPalette.accentHoverColor),
      ("recordText", MenuBarPalette.recordTextColor),
      ("success", MenuBarPalette.successColor),
      ("warningText", MenuBarPalette.warningTextColor),
    ]
    let thumbText: [(name: String, color: NSColor)] = [
      ("ink", MenuBarPalette.inkColor),
      ("body", MenuBarPalette.bodyColor),
      ("textSecondary", MenuBarPalette.textSecondaryColor),
      ("recordTextOnThumb", MenuBarPalette.recordTextOnThumbColor),
      ("success", MenuBarPalette.successColor),
      ("warningText", MenuBarPalette.warningTextColor),
    ]
    var pairs: [ContrastPair] = []
    let canvasSurfaces: [(name: String, color: NSColor)] = [
      ("popoverBackground", MenuBarPalette.popoverBackgroundColor),
      ("cardSurface", MenuBarPalette.cardSurfaceColor),
    ]
    for background in canvasSurfaces {
      for foreground in panelText {
        pairs.append(ContrastPair(foreground: foreground, background: background))
      }
    }
    let thumb = (name: "thumb", color: MenuBarPalette.thumbColor)
    for foreground in thumbText {
      pairs.append(ContrastPair(foreground: foreground, background: thumb))
    }
    let ink = (name: "ink", color: MenuBarPalette.inkColor)
    for background in [
      (name: "raisedSurface", color: MenuBarPalette.raisedSurfaceColor),
      (name: "selected", color: MenuBarPalette.selectedColor),
    ] {
      pairs.append(ContrastPair(foreground: ink, background: background))
    }
    pairs.append(
      ContrastPair(
        foreground: (name: "body", color: MenuBarPalette.bodyColor),
        background: (name: "track", color: MenuBarPalette.trackColor)
      )
    )
    let onAccent = (name: "onAccent", color: MenuBarPalette.onAccentColor)
    for background in [
      (name: "accent", color: MenuBarPalette.accentColor),
      (name: "accentHover", color: MenuBarPalette.accentHoverColor),
    ] {
      pairs.append(ContrastPair(foreground: onAccent, background: background))
    }
    XCTAssertEqual(pairs.count, 29, "every contrast pair is checked")

    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      for pair in pairs {
        let background = try resolvedColor(pair.background.color, in: appearance)
        XCTAssertEqual(
          background.alpha,
          1,
          accuracy: 0.001,
          "\(pair.background.name) in \(appearance.rawValue) must be opaque"
        )
        let foreground = try resolvedColor(pair.foreground.color, in: appearance)
        let ratio = contrastRatio(foreground, on: background)
        XCTAssertGreaterThanOrEqual(
          ratio,
          4.5,
          "\(pair.foreground.name) on \(pair.background.name) in "
            + "\(appearance.rawValue) is "
            + String(format: "%.2f", ratio) + ":1"
        )
      }

      let panelBg = try resolvedColor(
        MenuBarPalette.popoverBackgroundColor,
        in: appearance
      )
      let bannerFill = try resolvedColor(
        MenuBarPalette.errorBannerFillColor,
        in: appearance
      )
      let bannerSurface = composite(bannerFill, over: panelBg)
      let warningFg = try resolvedColor(
        MenuBarPalette.warningTextColor,
        in: appearance
      )
      let bannerRatio = contrastRatio(warningFg, on: bannerSurface)
      XCTAssertGreaterThanOrEqual(
        bannerRatio,
        4.5,
        "warningText on errorBannerFill over popoverBackground in "
          + "\(appearance.rawValue) is "
          + String(format: "%.2f", bannerRatio) + ":1"
      )
    }
  }
}

/// Renders the Linen Cobalt popover through the live SwiftUI view for both
/// appearances and the three review states (idle, recording, disconnected).
/// Each bitmap must be the 360 pt panel at the window backing scale, must not
/// be blank (at least 40 distinct colours) and must paint the palette's popover
/// background in the corner. When `D3200_POPOVER_SNAPSHOT_DIR` is set the PNGs
/// are written there; otherwise they go to a temporary directory this test
/// removes.
final class MenuBarPopoverSnapshotTests: XCTestCase {
  private enum SnapshotVariant: String, CaseIterable {
    case idle
    case recording
    case disconnected
  }

  private enum SnapshotAppearance: String, CaseIterable {
    case light
    case dark

    var appearanceName: NSAppearance.Name {
      self == .light ? .aqua : .darkAqua
    }
  }

  private struct SnapshotColor {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
  }

  private struct RenderedSnapshot {
    let bitmap: NSBitmapImageRep
    let height: CGFloat
    let scale: CGFloat
  }

  /// Prototype mini-chart bar heights out of 64, oldest to newest.
  private static let prototypeMiniHeights: [Double] = [
    10, 24, 29, 21, 4, 20, 52, 47, 37, 26, 9, 3,
    24, 19, 34, 11, 8, 46, 54, 20, 6, 27, 52, 22,
  ]

  override func setUpWithError() throws {
    try super.setUpWithError()
    // The popover copy is the built-in zh table.
    MenuBarStrings.resetForTesting()
  }

  override func tearDownWithError() throws {
    MenuBarStrings.resetForTesting()
    try super.tearDownWithError()
  }

  func testRendersTheSixPopoverSnapshots() throws {
    let directory = snapshotDirectory()
    for appearance in SnapshotAppearance.allCases {
      for variant in SnapshotVariant.allCases {
        let label = "\(appearance.rawValue)/\(variant.rawValue)"
        let result = try render(variant: variant, appearance: appearance)
        let rep = result.bitmap

        XCTAssertEqual(
          rep.size.width,
          MenuBarPopoverMetrics.width,
          accuracy: 0.01,
          "\(label): bitmap must be 360 pt wide"
        )
        XCTAssertEqual(
          rep.size.height,
          result.height,
          accuracy: 0.01,
          "\(label): bitmap must be the fitting height"
        )
        XCTAssertEqual(
          rep.pixelsWide,
          Int((MenuBarPopoverMetrics.width * result.scale).rounded()),
          "\(label): width must be 360 pt at backing scale \(result.scale)"
        )
        XCTAssertEqual(
          rep.pixelsHigh,
          Int((result.height * result.scale).rounded()),
          "\(label): height must be the fitting height at the backing scale"
        )
        XCTAssertEqual(
          result.height,
          expectedHeight(for: variant),
          accuracy: 0.5,
          "\(label): fitting height must match the height oracle"
        )

        let colors = distinctColorCount(in: rep)
        XCTAssertGreaterThanOrEqual(
          colors,
          40,
          "\(label): rendered bitmap must not be blank "
            + "(\(colors) distinct colours)"
        )

        let expected = try expectedBackground(for: appearance)
        let corner = try cornerColor(in: rep)
        XCTAssertEqual(
          corner.red,
          expected.red,
          accuracy: 1.0 / 255,
          "\(label): corner pixel red must be the popover background"
        )
        XCTAssertEqual(
          corner.green,
          expected.green,
          accuracy: 1.0 / 255,
          "\(label): corner pixel green must be the popover background"
        )
        XCTAssertEqual(
          corner.blue,
          expected.blue,
          accuracy: 1.0 / 255,
          "\(label): corner pixel blue must be the popover background"
        )

        let png = try XCTUnwrap(
          rep.representation(using: .png, properties: [:]),
          "\(label): bitmap must encode as PNG"
        )
        let url = directory.appendingPathComponent(
          "popover-\(appearance.rawValue)-\(variant.rawValue).png"
        )
        try png.write(to: url, options: .atomic)
      }
    }
  }

  // MARK: - Fixtures

  private func expectedHeight(for variant: SnapshotVariant) -> CGFloat {
    switch variant {
    case .idle:
      return MenuBarPopoverMetrics.expectedHeight(
        isLive: false,
        rowCount: 1,
        errorLines: 0,
        alertCount: 2
      )
    case .recording:
      return MenuBarPopoverMetrics.expectedHeight(
        isLive: true,
        rowCount: 2,
        errorLines: 0,
        alertCount: 0
      )
    case .disconnected:
      return MenuBarPopoverMetrics.expectedHeight(
        isLive: false,
        rowCount: 1,
        errorLines: 0,
        alertCount: 0
      )
    }
  }

  private func makeContext(
    for variant: SnapshotVariant
  ) -> MenuBarPopoverContext {
    let strings = MenuBarStrings.zh
    switch variant {
    case .idle:
      return MenuBarPopoverContext(
        connected: true,
        deviceName: "soundcore Work",
        micBattery: 82,
        boxBattery: 60,
        audioProfile: "shirt",
        stateLabel: strings.stateConnected,
        canStart: true,
        defaultInputState: .isDefault,
        recentAlerts: [
          MenuBarAlertPresentation(
            id: UUID(),
            timeText: "10:24",
            title: "Device disconnected",
            body: "Recording stopped on the device"
          ),
          MenuBarAlertPresentation(
            id: UUID(),
            timeText: "10:02",
            title: "Recording saved",
            body: "The take was saved to the library"
          ),
        ]
      )
    case .recording:
      // The Dart ARB owns the recording state word and the elapsed-status
      // template; neither is a field of the frozen 58-entry MenuBarStrings
      // table. The escapes keep this source ASCII while rendering the zh copy.
      let recorded = "\u{5DF2}\u{5F55}"
      let recording = "\u{5F55}\u{97F3}\u{4E2D}"
      return MenuBarPopoverContext(
        connected: true,
        recording: true,
        deviceName: "soundcore Work",
        micBattery: 82,
        boxBattery: 60,
        audioProfile: "shirt",
        stateLabel: recording,
        status: "\(recorded) 01:23",
        canPause: true,
        canStop: true,
        defaultInputState: .isDefault
      )
    case .disconnected:
      return MenuBarPopoverContext(
        audioProfile: "shirt",
        stateLabel: strings.stateDisconnected,
        canScan: true,
        defaultInputState: .notDefault
      )
    }
  }

  private func makeLevelHistory(
    for variant: SnapshotVariant
  ) -> MenuBarLevelHistory {
    let history = MenuBarLevelHistory()
    guard variant == .recording else { return history }
    history.publishes = true
    for miniHeight in Self.prototypeMiniHeights {
      // Invert the live bar ramp: a prototype bar h out of 64 tall maps to the
      // dB that fills the same fraction of the 56 pt plot, -60 dB (3 pt) to
      // -6 dB (56 pt).
      let fraction = min(max(miniHeight / 64, 0), 1)
      history.push(-60 + fraction * 54)
    }
    history.publish()
    return history
  }

  private func makeView(
    variant: SnapshotVariant,
    history: MenuBarLevelHistory
  ) -> MenuBarPopoverView {
    MenuBarPopoverView(
      model: MenuBarPopoverModel(
        context: makeContext(for: variant),
        strings: MenuBarStrings.zh
      ),
      levelHistory: history,
      onAction: { _ in },
      onShowWindow: {},
      onShowAllCommands: { _ in },
      onClose: {},
      onLayoutChange: {}
    )
  }

  // MARK: - Rendering

  private func render(
    variant: SnapshotVariant,
    appearance: SnapshotAppearance
  ) throws -> RenderedSnapshot {
    let nsAppearance = try XCTUnwrap(
      NSAppearance(named: appearance.appearanceName),
      "named appearance \(appearance.appearanceName.rawValue) must exist"
    )
    let history = makeLevelHistory(for: variant)
    let root = makeView(variant: variant, history: history)
    let hosting = NSHostingView(rootView: root)
    hosting.frame = NSRect(
      x: 0,
      y: 0,
      width: MenuBarPopoverMetrics.width,
      height: MenuBarPopoverMetrics.minHeight
    )
    hosting.layoutSubtreeIfNeeded()
    let height = MenuBarPopoverController.clampedHeight(
      fitting: hosting.fittingSize.height
    )
    let window = NSWindow(
      contentRect: NSRect(
        x: -10_000,
        y: -10_000,
        width: MenuBarPopoverMetrics.width,
        height: height
      ),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = nsAppearance
    window.contentView = hosting
    hosting.appearance = nsAppearance
    hosting.frame = NSRect(
      x: 0,
      y: 0,
      width: MenuBarPopoverMetrics.width,
      height: height
    )
    hosting.layoutSubtreeIfNeeded()
    hosting.displayIfNeeded()
    // SwiftUI finishes its first layout and appearance pass on the next
    // run-loop turn; cache the display after it settles.
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    hosting.layoutSubtreeIfNeeded()
    hosting.displayIfNeeded()
    addTeardownBlock {
      window.orderOut(nil)
      window.contentView = nil
      _ = history
    }

    let scale = window.backingScaleFactor
    let bounds = hosting.bounds
    let rep = try XCTUnwrap(
      hosting.bitmapImageRepForCachingDisplay(in: bounds),
      "the hosting view must produce a caching bitmap"
    )
    hosting.cacheDisplay(in: bounds, to: rep)
    return RenderedSnapshot(bitmap: rep, height: height, scale: scale)
  }

  // MARK: - Pixel checks

  private func distinctColorCount(in rep: NSBitmapImageRep) -> Int {
    if !rep.isPlanar, rep.bitsPerSample == 8, rep.samplesPerPixel >= 3,
       let data = rep.bitmapData {
      let bytesPerPixel = rep.bitsPerPixel / 8
      var colors = Set<UInt32>()
      for row in 0..<rep.pixelsHigh {
        let base = data + row * rep.bytesPerRow
        for column in 0..<rep.pixelsWide {
          let pixel = base + column * bytesPerPixel
          let key = UInt32(pixel[0]) << 16
            | UInt32(pixel[1]) << 8
            | UInt32(pixel[2])
          colors.insert(key)
        }
      }
      return colors.count
    }
    var colors = Set<UInt32>()
    for row in 0..<rep.pixelsHigh {
      for column in 0..<rep.pixelsWide {
        guard let color = rep.colorAt(x: column, y: row)?
          .usingColorSpace(.sRGB) else { continue }
        let key = UInt32((color.redComponent * 255).rounded()) << 16
          | UInt32((color.greenComponent * 255).rounded()) << 8
          | UInt32((color.blueComponent * 255).rounded())
        colors.insert(key)
      }
    }
    return colors.count
  }

  /// Reads the corner pixel in the bitmap's own sample values. The caching
  /// bitmap stores the rendered sRGB bytes directly; asking AppKit to convert
  /// the tagged calibrated-RGB colour to sRGB again would shift the values.
  private func cornerColor(in rep: NSBitmapImageRep) throws -> SnapshotColor {
    let color = try XCTUnwrap(
      rep.colorAt(x: 0, y: 0),
      "the corner pixel must exist"
    )
    return SnapshotColor(
      red: color.redComponent,
      green: color.greenComponent,
      blue: color.blueComponent
    )
  }

  private func expectedBackground(
    for appearance: SnapshotAppearance
  ) throws -> SnapshotColor {
    let nsAppearance = try XCTUnwrap(
      NSAppearance(named: appearance.appearanceName)
    )
    var converted: NSColor?
    nsAppearance.performAsCurrentDrawingAppearance {
      converted = MenuBarPalette.popoverBackgroundColor.usingColorSpace(.sRGB)
    }
    let color = try XCTUnwrap(
      converted,
      "the popover background must resolve to sRGB"
    )
    return SnapshotColor(
      red: color.redComponent,
      green: color.greenComponent,
      blue: color.blueComponent
    )
  }

  private func snapshotDirectory() -> URL {
    let manager = FileManager.default
    if let raw = ProcessInfo.processInfo.environment[
      "D3200_POPOVER_SNAPSHOT_DIR"
    ], !raw.isEmpty {
      let directory = URL(fileURLWithPath: raw, isDirectory: true)
      try? manager.createDirectory(
        at: directory,
        withIntermediateDirectories: true
      )
      return directory
    }
    let directory = manager.temporaryDirectory.appendingPathComponent(
      "d3200-popover-snapshots-\(UUID().uuidString)",
      isDirectory: true
    )
    try? manager.createDirectory(
      at: directory,
      withIntermediateDirectories: true
    )
    addTeardownBlock {
      try? manager.removeItem(at: directory)
    }
    return directory
  }
}
