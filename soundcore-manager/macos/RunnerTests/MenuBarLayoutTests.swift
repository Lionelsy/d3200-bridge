import Cocoa
import SwiftUI
import XCTest
@testable import Soundcore_Manager

/// Pins the compact popover geometry: one two-line status header (52 pt
/// minimum), a sound-field chip row, a permanent default-input row, a list of
/// equal-height 34 pt rows (结束/开始, 暂停/继续, 更多…, 打开工作台) and an
/// optional recent-alerts block. The panel is a menu, not a form: there are no
/// pickers or footer toolbars whose heights could drift apart.
final class MenuBarLayoutTests: XCTestCase {
  func testPopoverMatchesTheCompactRowGeometry() {
    XCTAssertEqual(MenuBarPopoverMetrics.width, 300)
    XCTAssertEqual(MenuBarPopoverMetrics.minHeight, 120)
    XCTAssertEqual(MenuBarPopoverMetrics.maxHeight, 360)
    XCTAssertEqual(MenuBarPopoverMetrics.headerHeight, 52)
    XCTAssertEqual(MenuBarPopoverMetrics.rowHeight, 34)
    XCTAssertEqual(MenuBarPopoverMetrics.rowGap, 2)
    XCTAssertEqual(MenuBarPopoverMetrics.alertCaptionHeight, 16)
    XCTAssertEqual(MenuBarPopoverMetrics.alertRowHeight, 38)
    XCTAssertEqual(MenuBarPopoverMetrics.maxRecentAlerts, 5)
    XCTAssertEqual(MenuBarPopoverMetrics.horizontalPadding, 10)
    XCTAssertEqual(MenuBarPopoverMetrics.verticalPadding, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.rowInset, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(MenuBarPopoverDevice.maxCount, 8)
  }

  /// The header and every action row share one 8 pt inset inside the
  /// 10 pt panel padding. In the fixed 300 pt panel that puts the content left
  /// edge at 18 pt and every trailing control at 282 pt on every line, so the
  /// two horizontal grids cannot drift apart again.
  func testHeaderAndActionRowsShareOneHorizontalGrid() {
    let leading = MenuBarPopoverMetrics.horizontalPadding
      + MenuBarPopoverMetrics.rowInset
    let trailing = MenuBarPopoverMetrics.width
      - MenuBarPopoverMetrics.horizontalPadding
      - MenuBarPopoverMetrics.rowInset

    XCTAssertEqual(leading, 18)
    XCTAssertEqual(trailing, 282)
    XCTAssertEqual(trailing - leading, 264)
    XCTAssertGreaterThan(MenuBarPopoverMetrics.rowInset, 0)
    XCTAssertLessThan(
      MenuBarPopoverMetrics.rowInset,
      MenuBarPopoverMetrics.width / 2,
      "the inset must leave the row title the majority of the panel"
    )
  }

  func testFittingHeightIsClampedTo120Through360() {
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 0), 120)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 119), 120)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 266), 266)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 360), 360)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 800), 360)
  }

  /// Idle connected panel: header, one transport row, the permanent
  /// sound-field and default-input rows, the two footer rows, two rules
  /// (1 pt each plus 5 pt above and below) and the vertical padding. The
  /// fitting height is what the hosting view reports; it must stay well inside
  /// the clamp.
  func testIdlePanelHeightFitsInsideTheClamp() {
    let idle = panelHeight(transportRows: 1)
    XCTAssertEqual(idle, 266)
    XCTAssertGreaterThanOrEqual(idle, MenuBarPopoverMetrics.minHeight)
    XCTAssertLessThanOrEqual(idle, MenuBarPopoverMetrics.maxHeight)
  }

  /// Recording adds one row (暂停/继续). Even with a two-line error row the
  /// panel stays below the 360 pt clamp.
  func testRecordingAndErrorPanelStayInsideTheClamp() {
    let recording = panelHeight(transportRows: 2)
    XCTAssertEqual(recording, 302)
    // A two-line 11 pt banner plus its vertical padding measures 38 pt on the
    // live view.
    let withError = panelHeight(transportRows: 2, errorLines: 2)
    XCTAssertEqual(withError, 340)
    XCTAssertLessThanOrEqual(withError, MenuBarPopoverMetrics.maxHeight)
  }

  func testContentSizeUsesTheFixedWidthAndSizedHeight() {
    let controller = MenuBarPopoverController()
    XCTAssertEqual(controller.popover.contentSize.width, 300)
    XCTAssertGreaterThanOrEqual(controller.popover.contentSize.height, 120)
    XCTAssertLessThanOrEqual(controller.popover.contentSize.height, 360)
  }

  // MARK: - Row order, rules and height

  /// The panel is header + optional error + rule + one group of transport,
  /// sound-field and default-input rows + optional recent-alerts block + rule +
  /// two footer rows. Each rule block is `separatorHeight` plus the 5 pt the
  /// view pads above and below it; rows inside a group sit `rowGap` apart, and
  /// the alerts block is an 18 pt caption strip plus 40 pt per alert. The
  /// fitting height is the single arithmetic model every layout test shares.
  private func panelHeight(
    transportRows: Int,
    errorLines: Int = 0,
    alertCount: Int = 0
  ) -> CGFloat {
    let errorBlock: CGFloat = errorLines == 0 ? 0 : 10 + 14 * CGFloat(errorLines)
    let groupARows = CGFloat(transportRows + 2)
    let groupASpacing = CGFloat(transportRows + 1) * MenuBarPopoverMetrics.rowGap
    let footerBlock = 2 * MenuBarPopoverMetrics.rowHeight
      + MenuBarPopoverMetrics.rowGap
    let ruleBlock = 2 * (MenuBarPopoverMetrics.separatorHeight + 10)
    let alertBlock: CGFloat = alertCount == 0 ? 0 : 18 + 40 * CGFloat(alertCount)
    return MenuBarPopoverMetrics.headerHeight
      + errorBlock
      + groupARows * MenuBarPopoverMetrics.rowHeight
      + groupASpacing
      + footerBlock
      + ruleBlock
      + 2 * MenuBarPopoverMetrics.verticalPadding
      + alertBlock
  }

  /// The row-ID contract decides the height: one transport row plus the
  /// sound-field, default-input and two footer rows is 266 pt, two transport
  /// rows are 302 pt. A state that outgrew the 360 pt clamp fails here instead
  /// of only on screen.
  func testTransportRowCountDrivesTheHeightInThirtyFourPointStepsWithTwoPointGaps() {
    let cases: [(
      name: String,
      context: MenuBarPopoverContext,
      rows: [MenuBarTransportRowID]
    )] = [
      ("idle unbound", MenuBarPopoverContext(), [.scan]),
      ("scanning", MenuBarPopoverContext(scanning: true), [.stopScan]),
      (
        "connected idle",
        MenuBarPopoverContext(connected: true),
        [.startRecording]
      ),
      (
        "queued start",
        MenuBarPopoverContext(
          connected: true,
          stateLabel: "正在保存上一段…",
          canStop: true
        ),
        [.cancelQueuedStart]
      ),
      ("busy", MenuBarPopoverContext(connected: true, busy: true), [.wait]),
      (
        "recording",
        MenuBarPopoverContext(recording: true),
        [.stopRecording, .pauseRecording]
      ),
      (
        "paused connected",
        MenuBarPopoverContext(connected: true, paused: true),
        [.stopRecording, .resumeRecording]
      ),
      (
        "paused offline",
        MenuBarPopoverContext(paused: true),
        [.stopRecording, .connectDevice]
      ),
      (
        "unknown offline bound",
        MenuBarPopoverContext(bound: true, stateLabel: "录音状态待确认"),
        [.takeStateUnknown, .connectDevice]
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
      let height = panelHeight(transportRows: rowCount)
      XCTAssertEqual(
        height,
        rowCount == 1 ? 266 : 302,
        "\(entry.name) must use the fixed row/rule budget"
      )
      XCTAssertEqual(
        MenuBarPopoverController.clampedHeight(fitting: height),
        height,
        "\(entry.name) must not be clamped"
      )
      XCTAssertGreaterThanOrEqual(height, MenuBarPopoverMetrics.minHeight)
      XCTAssertLessThanOrEqual(height, MenuBarPopoverMetrics.maxHeight)
      XCTAssertEqual(
        panelHeight(transportRows: rowCount + 1) - height,
        MenuBarPopoverMetrics.rowHeight + MenuBarPopoverMetrics.rowGap,
        "\(entry.name): each extra transport row adds 34 pt plus the 2 pt gap"
      )
    }
  }

  /// The sound-field row and the default-input row are permanent: even the
  /// smallest state carries both, so the old 「optional 30 pt row」 arithmetic
  /// no longer applies. Together with the two footer rows they form a fixed
  /// 142 pt budget that does not depend on the transport state.
  func testProfileAndDefaultInputRowsKeepTheFixedBudget() {
    let oneTransportRow = panelHeight(transportRows: 1)
    XCTAssertEqual(oneTransportRow, 266)
    let fixedRows = 4 * MenuBarPopoverMetrics.rowHeight
      + 3 * MenuBarPopoverMetrics.rowGap
    XCTAssertEqual(fixedRows, 142)
    let headerTransportAndChrome = MenuBarPopoverMetrics.headerHeight
      + MenuBarPopoverMetrics.rowHeight
      + 2 * (MenuBarPopoverMetrics.separatorHeight + 10)
      + 2 * MenuBarPopoverMetrics.verticalPadding
    XCTAssertEqual(oneTransportRow - headerTransportAndChrome, fixedRows)
    XCTAssertEqual(
      panelHeight(transportRows: 2) - oneTransportRow,
      MenuBarPopoverMetrics.rowHeight + MenuBarPopoverMetrics.rowGap
    )
    for rows in 1...2 {
      let height = panelHeight(transportRows: rows)
      XCTAssertEqual(
        MenuBarPopoverController.clampedHeight(fitting: height),
        height,
        "the fixed rows must not push the panel into the clamp"
      )
    }
  }

  /// Each recent alert adds a 38 pt row and a 2 pt gap under the 16 pt
  /// caption: 18 pt of chrome plus 40 pt per alert. One alert still fits, two
  /// already exceed the 360 pt ceiling, so the clamp — not the content —
  /// decides the panel height from then on.
  func testRecentAlertsAddFortyPointsEachAndClampAtTheCeiling() {
    XCTAssertEqual(panelHeight(transportRows: 1, alertCount: 1), 324)
    XCTAssertEqual(panelHeight(transportRows: 1, alertCount: 2), 364)
    XCTAssertEqual(panelHeight(transportRows: 1, alertCount: 5), 484)
    XCTAssertEqual(
      MenuBarPopoverController.clampedHeight(
        fitting: panelHeight(transportRows: 1, alertCount: 1)
      ),
      324
    )
    XCTAssertEqual(
      MenuBarPopoverController.clampedHeight(
        fitting: panelHeight(transportRows: 1, alertCount: 2)
      ),
      360
    )
    XCTAssertEqual(
      MenuBarPopoverController.clampedHeight(
        fitting: panelHeight(transportRows: 1, alertCount: 5)
      ),
      360
    )
    XCTAssertEqual(MenuBarPopoverMetrics.maxRecentAlerts, 5)
  }

  /// The 「更多…」 menu hangs `menuAnchorGap` below that row, and the two rules
  /// that bracket the transport rows are one `separatorHeight` each.
  func testFooterAnchorAndRulesKeepTheirPinnedGeometry() throws {
    XCTAssertEqual(MenuBarPopoverMetrics.menuAnchorGap, 4)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(
      2 * (MenuBarPopoverMetrics.separatorHeight + 10),
      22,
      "header/footer rule blocks are 11 pt each"
    )

    // Verify the geometry against the real anchor view the footer row
    // publishes. A bottom-left (non-flipped) anchor would put the pop-up
    // point above the row, where the menu covers 「更多…」 and 「打开工作台」.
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

  /// WCAG 2.x contrast. Translucent system colours are composited over the
  /// opaque panel first (Dark Aqua's secondary label is 55% white).
  private func contrastRatio(
    _ foreground: RGBA,
    on background: RGBA
  ) -> Double {
    let alpha = foreground.alpha
    let composited = RGBA(
      red: foreground.red * alpha + background.red * (1 - alpha),
      green: foreground.green * alpha + background.green * (1 - alpha),
      blue: foreground.blue * alpha + background.blue * (1 - alpha),
      alpha: 1
    )
    let foregroundLuminance = relativeLuminance(composited)
    let backgroundLuminance = relativeLuminance(background)
    return (max(foregroundLuminance, backgroundLuminance) + 0.05)
      / (min(foregroundLuminance, backgroundLuminance) + 0.05)
  }

  /// Every readable header colour must clear 4.5:1 on the panel in both
  /// appearances. AppKit's own secondaryLabelColor is 3.95:1 and
  /// tertiaryLabelColor 1.88:1 in Aqua — the values the fixed palette replaces.
  func testPopoverTextPaletteClearsTheContrastFloorInBothAppearances() throws {
    let semanticColors: [(name: String, color: NSColor)] = [
      ("textSecondary", MenuBarPalette.textSecondaryColor),
      ("textMuted", MenuBarPalette.textMutedColor),
      ("warningText", MenuBarPalette.warningTextColor),
    ]
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      let panel = try resolvedColor(.windowBackgroundColor, in: appearance)
      XCTAssertEqual(
        panel.alpha,
        1,
        accuracy: 0.001,
        "\(appearance.rawValue) panel must be opaque"
      )
      for entry in semanticColors {
        let ratio = contrastRatio(
          try resolvedColor(entry.color, in: appearance),
          on: panel
        )
        XCTAssertGreaterThanOrEqual(
          ratio,
          4.5,
          "\(entry.name) in \(appearance.rawValue) is "
            + String(format: "%.2f", ratio) + ":1"
        )
      }
    }

    let aquaPanel = try resolvedColor(.windowBackgroundColor, in: .aqua)
    let legacySecondary = contrastRatio(
      try resolvedColor(.secondaryLabelColor, in: .aqua),
      on: aquaPanel
    )
    let legacyTertiary = contrastRatio(
      try resolvedColor(.tertiaryLabelColor, in: .aqua),
      on: aquaPanel
    )
    XCTAssertLessThan(
      legacySecondary,
      4.5,
      "secondaryLabelColor is why the palette pins a darker Aqua grey"
    )
    XCTAssertLessThan(
      legacyTertiary,
      4.5,
      "tertiaryLabelColor is the 1.9:1 colour the palette replaced"
    )
    XCTAssertGreaterThan(legacySecondary, legacyTertiary)
  }

  /// The Aqua branch is a fixed warm grey, and Dark Aqua hands back to
  /// the system tokens so the panel follows the OS.
  func testPopoverPalettePinsItsLightValuesAndDarkTokens() throws {
    let cases: [(
      name: String,
      color: NSColor,
      light: (red: CGFloat, green: CGFloat, blue: CGFloat),
      dark: NSColor
    )] = [
      (
        "textSecondary",
        MenuBarPalette.textSecondaryColor,
        (0x56, 0x5A, 0x52),
        .labelColor
      ),
      (
        "textMuted",
        MenuBarPalette.textMutedColor,
        (0x64, 0x68, 0x5F),
        .secondaryLabelColor
      ),
      (
        "warningText",
        MenuBarPalette.warningTextColor,
        (0x8F, 0x5A, 0x12),
        .systemOrange
      ),
    ]
    for entry in cases {
      let aqua = try resolvedColor(entry.color, in: .aqua)
      XCTAssertEqual(
        aqua.red,
        entry.light.red / 255,
        accuracy: 0.5 / 255,
        "\(entry.name) red"
      )
      XCTAssertEqual(
        aqua.green,
        entry.light.green / 255,
        accuracy: 0.5 / 255,
        "\(entry.name) green"
      )
      XCTAssertEqual(
        aqua.blue,
        entry.light.blue / 255,
        accuracy: 0.5 / 255,
        "\(entry.name) blue"
      )
      XCTAssertEqual(aqua.alpha, 1, accuracy: 0.001, "\(entry.name) alpha")

      let dark = try resolvedColor(entry.color, in: .darkAqua)
      let token = try resolvedColor(entry.dark, in: .darkAqua)
      XCTAssertEqual(dark.red, token.red, accuracy: 0.001, entry.name)
      XCTAssertEqual(dark.green, token.green, accuracy: 0.001, entry.name)
      XCTAssertEqual(dark.blue, token.blue, accuracy: 0.001, entry.name)
      XCTAssertEqual(dark.alpha, token.alpha, accuracy: 0.001, entry.name)
      XCTAssertGreaterThan(
        relativeLuminance(dark),
        relativeLuminance(aqua),
        "\(entry.name) must lighten in Dark Aqua"
      )
    }
  }
}
