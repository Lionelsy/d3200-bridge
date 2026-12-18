import Cocoa
import XCTest
@testable import Soundcore_Manager

/// Boundary behaviour of the pure window-frame recovery and first-launch size
/// policy. Every input is a synthetic `NSRect`; no `NSWindow` is created and no
/// connected screen is read.
final class WindowFrameRecoveryBoundaryTests: XCTestCase {
  // MARK: - Empty inputs

  /// A zero-sized frame or a screen list whose entries all have zero area is
  /// unreadable input and fails open. A mixed list still evaluates only the
  /// usable screens.
  func testZeroSizedFramesAndZeroAreaScreensAreIgnored() throws {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let zeroWidthFrame = NSRect(x: 100, y: 100, width: 0, height: 760)
    let zeroHeightFrame = NSRect(x: 100, y: 100, width: 1180, height: 0)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(zeroWidthFrame, visibleFrames: [screen])
    )
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(zeroHeightFrame, visibleFrames: [screen])
    )
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(.zero, visibleFrames: [screen])
    )

    let zeroWidthScreen = NSRect(x: 0, y: 0, width: 0, height: 900)
    let zeroHeightScreen = NSRect(x: 0, y: 0, width: 1440, height: 0)
    let offscreen = NSRect(x: 3000, y: 200, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(
        offscreen,
        visibleFrames: [zeroWidthScreen]
      )
    )
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(
        offscreen,
        visibleFrames: [zeroHeightScreen]
      )
    )
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(offscreen, visibleFrames: [.zero])
    )

    let mixed = [NSRect.zero, screen]
    let visibleFrame = NSRect(x: 100, y: 100, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(visibleFrame, visibleFrames: mixed),
      "the zero-area screen must not become a recovery target"
    )
    let recovered = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(offscreen, visibleFrames: mixed)
    )
    XCTAssertTrue(screen.contains(recovered))
  }

  // MARK: - Visibility threshold

  /// Exactly half of the frame's area on one screen meets the threshold
  /// (`>=`), so the placement is kept.
  func testAFrameKeepingExactlyHalfVisibleIsKept() {
    let frame = NSRect(x: 0, y: 0, width: 400, height: 100)
    let screen = NSRect(x: 0, y: 0, width: 200, height: 200)
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(frame, screen),
      20000,
      "the fixture must keep exactly half of the frame visible"
    )
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(frame, visibleFrames: [screen]),
      "half visible meets the threshold and must be kept"
    )
  }

  /// The threshold is strict: any less than half visible brings the frame
  /// back, centered on the screen and shrunk to fit it.
  func testAFrameJustBelowHalfVisibleIsBroughtBack() throws {
    let frame = NSRect(x: 0, y: 0, width: 400, height: 100)
    let screen = NSRect(x: 0, y: 0, width: 199.998, height: 200)
    XCTAssertLessThan(
      WindowPreferencePolicy.intersectionArea(frame, screen),
      20000
    )
    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(frame, visibleFrames: [screen])
    )
    XCTAssertTrue(screen.contains(adjusted))
    XCTAssertEqual(adjusted.width, 199.998, accuracy: 1e-9)
    XCTAssertEqual(adjusted.height, 100)
    XCTAssertEqual(adjusted.origin.x, 0, accuracy: 1e-9)
    XCTAssertEqual(adjusted.origin.y, 50, accuracy: 1e-9)
  }

  // MARK: - Multiple screens

  /// Visibility is evaluated one screen at a time. Two screens that each hold
  /// less than half of the frame do not add up to a valid placement; the
  /// frame is recovered onto the screen with the largest overlap, and equal
  /// overlaps keep the first (main) screen.
  func testTwoPartialScreensAreEvaluatedPerScreenAndEqualAreasKeepTheFirst() throws {
    let frame = NSRect(x: 0, y: 0, width: 300, height: 100)
    let first = NSRect(x: 0, y: 0, width: 100, height: 200)
    let second = NSRect(x: 100, y: 0, width: 100, height: 200)
    XCTAssertEqual(WindowPreferencePolicy.intersectionArea(frame, first), 10000)
    XCTAssertEqual(WindowPreferencePolicy.intersectionArea(frame, second), 10000)
    let combined = WindowPreferencePolicy.intersectionArea(frame, first)
      + WindowPreferencePolicy.intersectionArea(frame, second)
    XCTAssertGreaterThan(
      combined,
      15000,
      "combined overlap exceeds the threshold while each screen alone does not"
    )

    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(
        frame,
        visibleFrames: [first, second]
      ),
      "a frame under half on each screen must be recovered"
    )
    XCTAssertEqual(adjusted, NSRect(x: 0, y: 50, width: 100, height: 100))
    XCTAssertTrue(first.contains(adjusted))
    XCTAssertFalse(second.contains(adjusted))
    XCTAssertEqual(adjusted.midX, first.midX)
    XCTAssertEqual(adjusted.midY, first.midY)
  }

  /// A screen positioned at a negative origin is a normal recovery target: a
  /// frame fully on it stays untouched, and an offscreen frame comes back
  /// centered on it with its size preserved.
  func testANegativeOriginScreenKeepsAndRecoversFrames() throws {
    let left = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
    let fullyVisible = NSRect(x: -1600, y: 100, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(fullyVisible, visibleFrames: [left])
    )

    let offscreen = NSRect(x: 100, y: 100, width: 1180, height: 760)
    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(offscreen, visibleFrames: [left])
    )
    XCTAssertTrue(left.contains(adjusted))
    XCTAssertEqual(adjusted.size, offscreen.size)
    XCTAssertEqual(adjusted.midX, left.midX)
    XCTAssertEqual(adjusted.midY, left.midY)
  }

  /// Only the axis that overflows the target screen is shrunk; the other axis
  /// keeps the remembered size.
  func testOnlyTheOverflowingAxisIsShrunk() throws {
    let screen = NSRect(x: 0, y: 0, width: 1024, height: 700)

    let wide = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(
        NSRect(x: 3000, y: 200, width: 2000, height: 500),
        visibleFrames: [screen]
      )
    )
    XCTAssertEqual(wide.width, 1024)
    XCTAssertEqual(wide.height, 500)
    XCTAssertTrue(screen.contains(wide))

    let tall = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(
        NSRect(x: 3000, y: 200, width: 800, height: 1200),
        visibleFrames: [screen]
      )
    )
    XCTAssertEqual(tall.width, 800)
    XCTAssertEqual(tall.height, 700)
    XCTAssertTrue(screen.contains(tall))
  }

  // MARK: - Intersection area

  /// Disjoint, edge-touching, zero-sized and null rectangles contribute no
  /// intersecting area; a partial overlap reports the exact shared area.
  func testIntersectionAreaOfDisjointAndEmptyRectsIsZero() {
    let rect = NSRect(x: 0, y: 0, width: 100, height: 100)
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(
        rect,
        NSRect(x: 50, y: 50, width: 100, height: 100)
      ),
      2500
    )
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(
        rect,
        NSRect(x: 200, y: 200, width: 100, height: 100)
      ),
      0
    )
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(
        rect,
        NSRect(x: 100, y: 0, width: 100, height: 100)
      ),
      0,
      "touching edges share no area"
    )
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(
        NSRect(x: 0, y: 0, width: 0, height: 100),
        rect
      ),
      0
    )
    XCTAssertEqual(
      WindowPreferencePolicy.intersectionArea(
        NSRect(x: 0, y: 0, width: 100, height: 0),
        rect
      ),
      0
    )
    XCTAssertEqual(WindowPreferencePolicy.intersectionArea(.null, rect), 0)
    XCTAssertEqual(WindowPreferencePolicy.intersectionArea(rect, .null), 0)
  }

  // MARK: - First-launch size

  /// A tiny usable visible frame clamps the first-launch size to the one-point
  /// floor, while a zero-width or zero-height (unreadable) frame keeps the
  /// desired size untouched.
  func testFittedContentSizeEnforcesTheOnePointFloor() {
    let desired = NSSize(width: 1180, height: 760)
    let tiny = WorkbenchWindowFramePolicy.fittedContentSize(
      desired,
      visibleFrame: NSRect(x: 0, y: 0, width: 0.5, height: 0.5)
    )
    XCTAssertEqual(tiny, NSSize(width: 1, height: 1))

    XCTAssertEqual(
      WorkbenchWindowFramePolicy.fittedContentSize(
        desired,
        visibleFrame: NSRect(x: 0, y: 0, width: 0, height: 500)
      ),
      desired,
      "a zero-width visible frame is unreadable and keeps the desired size"
    )
    XCTAssertEqual(
      WorkbenchWindowFramePolicy.fittedContentSize(
        desired,
        visibleFrame: NSRect(x: 0, y: 0, width: 500, height: 0)
      ),
      desired,
      "a zero-height visible frame is unreadable and keeps the desired size"
    )
  }
}
