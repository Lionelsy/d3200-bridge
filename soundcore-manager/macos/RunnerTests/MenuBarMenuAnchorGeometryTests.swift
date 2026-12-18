import Cocoa
import SwiftUI
import XCTest
@testable import Soundcore_Manager

/// Geometry and click-through contract of the footer menu anchor view.
///
/// `showMenu(_:anchoredTo:presenter:)` computes the `NSMenu.popUp` point in the
/// anchor's bounds coordinate space, so moving the anchor's frame must not move
/// the pop-up point inside the view. These tests host the real SwiftUI
/// representable and inject the menu presenter, so no real menu or popover is
/// shown.
final class MenuBarMenuAnchorGeometryTests: XCTestCase {
  // MARK: - Helpers

  /// Hosts the real `MenuBarMenuAnchorView` and returns the backing AppKit
  /// view it publishes. The host is removed from its superview on teardown.
  private func makeHostedAnchor(
    hostFrame: NSRect
  ) throws -> (host: NSHostingView<MenuBarMenuAnchorView>, view: NSView) {
    let anchor = MenuBarMenuAnchor()
    let host = NSHostingView(rootView: MenuBarMenuAnchorView(anchor: anchor))
    host.frame = hostFrame
    host.layoutSubtreeIfNeeded()
    addTeardownBlock {
      host.removeFromSuperview()
    }
    let view = try XCTUnwrap(
      anchor.view,
      "the representable must publish its backing AppKit view"
    )
    return (host, view)
  }

  // MARK: - Pop-up point

  /// The pop-up point is derived from the anchor's bounds, not its frame
  /// origin. After layout the representable sits at the origin; moving its
  /// frame origin afterwards separates the two coordinate spaces, and the
  /// presenter must still receive `(bounds.minX, bounds.maxY + gap)`.
  func testTheMenuPointUsesTheAnchorsOwnBounds() throws {
    let controller = MenuBarPopoverController()
    controller.allowsHeadlessMenuForTesting = true
    defer { controller.allowsHeadlessMenuForTesting = false }

    let (_, view) = try makeHostedAnchor(
      hostFrame: NSRect(x: 40, y: 12, width: 88, height: 18)
    )
    XCTAssertTrue(
      view.isFlipped,
      "the anchor must share the row's top-left coordinate space"
    )
    XCTAssertEqual(view.bounds.size.width, 88, accuracy: 0.5)
    XCTAssertEqual(view.bounds.size.height, 18, accuracy: 0.5)

    // Move the anchor away from the origin after layout so the bounds point
    // and the frame point no longer coincide. The assertion below pins the
    // precondition: macOS keeps the explicit origin until the next layout.
    view.frame.origin = NSPoint(x: 40, y: 12)
    XCTAssertEqual(view.frame.origin, NSPoint(x: 40, y: 12))
    XCTAssertEqual(view.bounds.origin, NSPoint.zero)

    let menu = NSMenu(title: "更多…")
    var presentedPoint: NSPoint?
    var presentedView: NSView?
    controller.showMenu(menu, anchoredTo: view) { _, point, anchorView in
      presentedPoint = point
      presentedView = anchorView
    }

    XCTAssertTrue(presentedView === view)
    let point = try XCTUnwrap(presentedPoint)
    let boundsPoint = NSPoint(
      x: view.bounds.minX,
      y: view.bounds.maxY + MenuBarPopoverMetrics.menuAnchorGap
    )
    let framePoint = NSPoint(
      x: view.frame.minX,
      y: view.frame.maxY + MenuBarPopoverMetrics.menuAnchorGap
    )
    XCTAssertEqual(point, boundsPoint)
    XCTAssertEqual(point.x, 0, accuracy: 0.5)
    XCTAssertEqual(point.y, 22, accuracy: 0.5)
    XCTAssertEqual(framePoint.x, 40, accuracy: 0.5)
    XCTAssertEqual(framePoint.y, 34, accuracy: 0.5)
    XCTAssertNotEqual(
      point,
      framePoint,
      "the pop-up point must not follow the anchor view's frame origin"
    )
  }

  // MARK: - Click-through

  /// The anchor only supplies a coordinate space for `NSMenu.popUp`; it must
  /// never intercept a click meant for the row underneath. A plain `NSView`
  /// at the same frame does hit the same point, so the parent-view coordinates
  /// are genuinely hittable.
  func testTheAnchorNeverSwallowsTheClick() throws {
    let (_, view) = try makeHostedAnchor(
      hostFrame: NSRect(x: 0, y: 0, width: 88, height: 18)
    )
    let insidePoints = [
      NSPoint(x: 1, y: 1),
      NSPoint(x: 44, y: 9),
      NSPoint(x: 87, y: 17),
    ]
    let outsidePoints = [
      NSPoint(x: -1, y: -1),
      NSPoint(x: 89, y: 19),
    ]
    for point in insidePoints + outsidePoints {
      let superPoint = view.convert(point, to: view.superview)
      XCTAssertNil(
        view.hitTest(superPoint),
        "hitTest must not return the anchor for point \(point)"
      )
    }

    let plain = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    XCTAssertTrue(
      plain.hitTest(NSPoint(x: 44, y: 9)) === plain,
      "the same points do hit an ordinary view at this frame"
    )
  }

  // MARK: - Menu tracking

  /// While the menu tracks, a second request must be ignored so one click
  /// opens one menu; the tracking flag must clear afterwards so the next
  /// genuine request still presents.
  func testAReentrantMenuRequestWhileTrackingIsIgnored() {
    let controller = MenuBarPopoverController()
    controller.allowsHeadlessMenuForTesting = true
    defer { controller.allowsHeadlessMenuForTesting = false }

    let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    let menu = NSMenu(title: "更多…")
    var outerCalls = 0
    var reentrantCalls = 0

    controller.showMenu(menu, anchoredTo: anchorView) { _, _, _ in
      outerCalls += 1
      XCTAssertTrue(controller.isMenuTracking)
      controller.showMenu(menu, anchoredTo: anchorView) { _, _, _ in
        reentrantCalls += 1
      }
    }

    XCTAssertEqual(outerCalls, 1)
    XCTAssertEqual(reentrantCalls, 0)
    XCTAssertFalse(controller.isMenuTracking)

    var nextCalls = 0
    controller.showMenu(menu, anchoredTo: anchorView) { _, _, _ in
      nextCalls += 1
    }
    XCTAssertEqual(nextCalls, 1, "the tracking flag must reset after the menu")
    XCTAssertFalse(controller.isMenuTracking)
  }
}
