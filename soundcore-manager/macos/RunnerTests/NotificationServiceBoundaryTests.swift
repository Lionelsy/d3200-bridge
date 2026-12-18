import Foundation
import XCTest
@testable import Soundcore_Manager

/// Boundary behaviour of the in-app alert service: per-alert counting without
/// native deduplication, the sound window across mute transitions, the
/// zero-badge `markAllRead` guard and the single-slot change callback.
///
/// Every instance is built with injected seams; the shared service is never
/// touched.
@MainActor
final class NotificationServiceBoundaryTests: XCTestCase {
  // MARK: - Helpers

  private final class RecordingDelivery: NotificationDelivering {
    var events: [AppAlertEvent] = []
    var result = true

    func deliver(_ event: AppAlertEvent) -> Bool {
      events.append(event)
      return result
    }
  }

  private func message(
    kind: String = "lowBattery",
    title: String = "提醒",
    body: String = "正文"
  ) throws -> SystemNotificationMessage {
    try XCTUnwrap(
      SystemNotificationMessage(arguments: [
        "kind": kind,
        "title": title,
        "body": body,
      ])
    )
  }

  // MARK: - No native deduplication

  /// Identical alerts are counted and delivered one by one, each with its own
  /// event ID. Cross-alert deduplication is a caller-side concern; the native
  /// service keeps every accepted alert.
  func testIdenticalAlertsAreNotDeduplicatedNatively() throws {
    let delivery = RecordingDelivery()
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false

    let alert = try message(
      kind: "lowBattery",
      title: "电量低",
      body: "请充电"
    )

    XCTAssertTrue(service.present(alert))
    XCTAssertTrue(service.present(alert))

    XCTAssertEqual(service.unreadCount, 2)
    XCTAssertEqual(service.recent.count, 2)
    XCTAssertEqual(delivery.events.count, 2)
    let ids = delivery.events.map(\.id)
    XCTAssertNotEqual(ids[0], ids[1])
    XCTAssertEqual(Set(ids).count, 2)
    XCTAssertEqual(service.recent.map(\.title), ["电量低", "电量低"])
    XCTAssertEqual(service.recent.map(\.body), ["请充电", "请充电"])
    XCTAssertEqual(delivery.events.map(\.title), ["电量低", "电量低"])
    XCTAssertEqual(delivery.events.map(\.body), ["请充电", "请充电"])
  }

  // MARK: - Sound window

  /// A muted alert never starts or advances the two-second sound window, so
  /// unmuting lets the next alert sound immediately. Only a real playback
  /// opens the window.
  func testAMutedAlertDoesNotConsumeTheSoundWindow() throws {
    let delivery = RecordingDelivery()
    var clock: TimeInterval = 100
    var plays = 0
    let service = NotificationService(
      delivery: delivery,
      now: { clock },
      makeID: { UUID() },
      playSound: { plays += 1 }
    )
    service.soundEnabled = false

    let muted = try message(title: "静音一")
    XCTAssertTrue(service.present(muted))
    XCTAssertEqual(plays, 0, "a muted alert stays silent")

    service.soundEnabled = true
    clock = 100.5
    let unmuted = try message(title: "解除静音")
    XCTAssertTrue(service.present(unmuted))
    XCTAssertEqual(
      plays,
      1,
      "the muted alert must not have consumed the sound window"
    )

    clock = 101.0
    let insideWindow = try message(title: "窗口内")
    XCTAssertTrue(service.present(insideWindow))
    XCTAssertEqual(plays, 1, "0.5 s after the playback stays silent")

    clock = 102.5
    let atBoundary = try message(title: "窗口到期")
    XCTAssertTrue(service.present(atBoundary))
    XCTAssertEqual(plays, 2, "exactly 2.0 s after the playback sounds again")
    XCTAssertEqual(service.unreadCount, 4)
    XCTAssertEqual(delivery.events.count, 4)
  }

  // MARK: - markAllRead and the change callback

  /// Clearing an already-zero badge is a no-op: no callback and no change to
  /// the empty recent list.
  func testMarkAllReadOnAZeroBadgeDoesNotNotify() {
    let delivery = RecordingDelivery()
    var changes = 0
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.onDidChange = { changes += 1 }

    service.markAllRead()

    XCTAssertEqual(service.unreadCount, 0)
    XCTAssertEqual(changes, 0)
    XCTAssertTrue(service.recent.isEmpty)
    XCTAssertTrue(delivery.events.isEmpty)
  }

  /// `onDidChange` holds one closure: assigning a new callback replaces the
  /// previous one, which is never invoked again.
  func testTheChangeCallbackIsAReplacedSingleSlot() throws {
    let delivery = RecordingDelivery()
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false
    var oldCalls = 0
    var newCalls = 0
    service.onDidChange = { oldCalls += 1 }
    service.onDidChange = { newCalls += 1 }

    let alert = try message(title: "提醒")
    XCTAssertTrue(service.present(alert))
    XCTAssertEqual(oldCalls, 0)
    XCTAssertEqual(newCalls, 1)

    service.markAllRead()
    XCTAssertEqual(oldCalls, 0)
    XCTAssertEqual(newCalls, 2)
    XCTAssertEqual(service.unreadCount, 0)
  }
}
