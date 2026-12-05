import Cocoa
import XCTest
@testable import Soundcore_Manager

/// Pins the compact popover geometry: one two-line status header plus a list of
/// equal-height rows (结束/开始, 暂停/继续, 更多…, 打开工作台). The panel is a
/// menu, not a form: there are no sections, pickers or footer toolbars whose
/// heights could drift apart.
final class MenuBarLayoutTests: XCTestCase {
  func testPopoverMatchesTheCompactRowGeometry() {
    XCTAssertEqual(MenuBarPopoverMetrics.width, 300)
    XCTAssertEqual(MenuBarPopoverMetrics.minHeight, 120)
    XCTAssertEqual(MenuBarPopoverMetrics.maxHeight, 360)
    XCTAssertEqual(MenuBarPopoverMetrics.headerHeight, 46)
    XCTAssertEqual(MenuBarPopoverMetrics.rowHeight, 30)
    XCTAssertEqual(MenuBarPopoverMetrics.horizontalPadding, 10)
    XCTAssertEqual(MenuBarPopoverMetrics.verticalPadding, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.rowInset, 8)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(MenuBarPopoverDevice.maxCount, 8)
  }

  /// VP-30: the header and every action row share one 8 pt inset inside the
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
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 174), 174)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 360), 360)
    XCTAssertEqual(MenuBarPopoverController.clampedHeight(fitting: 800), 360)
  }

  /// Idle connected panel: header, primary row, 更多…, 打开工作台, two
  /// separators (1 pt rule + 5 pt breathing room on each side) and vertical
  /// padding. The fitting height is what the hosting view reports; it must stay
  /// well inside the clamp.
  func testIdlePanelHeightFitsInsideTheClamp() {
    let separators: CGFloat =
      2 * (MenuBarPopoverMetrics.separatorHeight + 10)
    let idle = MenuBarPopoverMetrics.headerHeight
      + 3 * MenuBarPopoverMetrics.rowHeight
      + separators
      + 2 * MenuBarPopoverMetrics.verticalPadding
    XCTAssertEqual(idle, 174)
    XCTAssertGreaterThanOrEqual(idle, MenuBarPopoverMetrics.minHeight)
    XCTAssertLessThanOrEqual(idle, MenuBarPopoverMetrics.maxHeight)
  }

  /// Recording adds one row (暂停/继续). Even with a two-line error row the
  /// panel stays below the 360 pt clamp.
  func testRecordingAndErrorPanelStayInsideTheClamp() {
    let separators: CGFloat =
      2 * (MenuBarPopoverMetrics.separatorHeight + 10)
    let recording = MenuBarPopoverMetrics.headerHeight
      + 4 * MenuBarPopoverMetrics.rowHeight
      + separators
      + 2 * MenuBarPopoverMetrics.verticalPadding
    XCTAssertEqual(recording, 204)
    // Two 11 pt lines + 10 pt vertical padding = 36 pt. The error banner
    // moves above the transport rule (VP-32) but keeps this height budget.
    let withError = recording + 36
    XCTAssertEqual(withError, 240)
    XCTAssertLessThanOrEqual(withError, MenuBarPopoverMetrics.maxHeight)
  }

  func testContentSizeUsesTheFixedWidthAndSizedHeight() {
    let controller = MenuBarPopoverController()
    XCTAssertEqual(controller.popover.contentSize.width, 300)
    XCTAssertGreaterThanOrEqual(controller.popover.contentSize.height, 120)
    XCTAssertLessThanOrEqual(controller.popover.contentSize.height, 360)
  }

  // MARK: - Row order, rules and height

  /// The panel is header + optional error + rule + transport rows + rule +
  /// 更多… + 打开工作台. Every action row is `rowHeight`; each rule block is
  /// `separatorHeight` plus the 5 pt the view pads above and below it.
  private func panelHeight(transportRows: Int) -> CGFloat {
    let actionRows = CGFloat(transportRows + 2)
    let ruleBlock = MenuBarPopoverMetrics.separatorHeight + 10
    return MenuBarPopoverMetrics.headerHeight
      + actionRows * MenuBarPopoverMetrics.rowHeight
      + 2 * ruleBlock
      + 2 * MenuBarPopoverMetrics.verticalPadding
  }

  /// The row-ID contract decides the height: one transport row plus the two
  /// fixed footer rows is 174 pt, two transport rows are 204 pt. A state that
  /// outgrew the 360 pt clamp fails here instead of only on screen.
  func testTransportRowCountDrivesTheHeightInThirtyPointSteps() {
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
        rowCount == 1 ? 174 : 204,
        "\(entry.name) must use the fixed row/rule budget"
      )
      XCTAssertEqual(
        MenuBarPopoverController.clampedHeight(fitting: height),
        height,
        "\(entry.name) must not be clamped"
      )
      XCTAssertGreaterThanOrEqual(height, MenuBarPopoverMetrics.minHeight)
      XCTAssertLessThanOrEqual(height, MenuBarPopoverMetrics.maxHeight)
    }
  }

  /// The 「更多…」 menu hangs `menuAnchorGap` below that row, and the two rules
  /// that bracket the transport rows are one `separatorHeight` each.
  func testFooterAnchorAndRulesKeepTheirPinnedGeometry() {
    XCTAssertEqual(MenuBarPopoverMetrics.menuAnchorGap, 4)
    XCTAssertEqual(MenuBarPopoverMetrics.separatorHeight, 1)
    XCTAssertEqual(
      2 * (MenuBarPopoverMetrics.separatorHeight + 10),
      22,
      "header/footer rule blocks are 11 pt each"
    )
  }

  // MARK: - CP-65 semantic text contrast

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

  /// CP-65: every readable header colour must clear 4.5:1 on the panel in both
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

  /// CP-65: the Aqua branch is a fixed warm grey, and Dark Aqua hands back to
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
