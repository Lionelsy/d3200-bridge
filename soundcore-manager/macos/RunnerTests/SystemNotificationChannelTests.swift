import Foundation
import XCTest

@testable import Soundcore_Manager

/// In-app alert backend: the wire vocabulary, the unread/recent counters, the
/// alert-sound gate and the method-channel dispatch.
///
/// Every instance is built with injected seams; the shared service is never
/// touched, so these tests cannot leak alert state into the app-hosted runner.
@MainActor
final class SystemNotificationChannelTests: XCTestCase {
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
  ) -> SystemNotificationMessage {
    guard
      let message = SystemNotificationMessage(arguments: [
        "kind": kind,
        "title": title,
        "body": body,
      ])
    else {
      XCTFail("the fixture message must parse")
      return SystemNotificationMessage(arguments: [
        "kind": "lowBattery",
        "title": "fallback",
        "body": "fallback",
      ])!
    }
    return message
  }

  // MARK: - Wire vocabulary

  func testAlertKindRawValuesCoverTheWireVocabulary() {
    XCTAssertEqual(AppAlertKind.recordingDisconnected.rawValue, 1)
    XCTAssertEqual(AppAlertKind.lowBattery.rawValue, 2)
    XCTAssertEqual(AppAlertKind.bridgeUnhealthy.rawValue, 3)
    XCTAssertEqual(AppAlertKind.transcriptionDone.rawValue, 4)
    XCTAssertEqual(AppAlertKind.inputGuardPaused.rawValue, 5)
  }

  func testEveryWireNameParsesToItsKind() {
    let table: [(String, AppAlertKind)] = [
      ("recordingDisconnected", .recordingDisconnected),
      ("lowBattery", .lowBattery),
      ("bridgeUnhealthy", .bridgeUnhealthy),
      ("transcriptionDone", .transcriptionDone),
      ("inputGuardPaused", .inputGuardPaused),
    ]

    for (name, kind) in table {
      let parsed = SystemNotificationMessage(arguments: [
        "kind": name,
        "title": "标题",
        "body": "正文",
      ])
      XCTAssertNotNil(parsed, "the wire name \(name) must be accepted")
      XCTAssertEqual(parsed?.kind, kind, name)
      XCTAssertEqual(parsed?.title, "标题", name)
      XCTAssertEqual(parsed?.body, "正文", name)
    }
  }

  func testMalformedMessagesAreRejected() {
    XCTAssertNil(SystemNotificationMessage(arguments: nil))
    XCTAssertNil(SystemNotificationMessage(arguments: "send"))
    XCTAssertNil(SystemNotificationMessage(arguments: ["title": "T", "body": "B"]))
    XCTAssertNil(
      SystemNotificationMessage(arguments: ["kind": 1, "title": "T", "body": "B"])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: [
        "kind": "unknown",
        "title": "T",
        "body": "B",
      ])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: ["kind": "lowBattery", "body": "B"])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: ["kind": "lowBattery", "title": "T"])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: ["kind": "lowBattery", "title": 1, "body": "B"])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: [
        "kind": "lowBattery",
        "title": "   ",
        "body": "B",
      ])
    )
    XCTAssertNil(
      SystemNotificationMessage(arguments: [
        "kind": "lowBattery",
        "title": "T",
        "body": "\n\t ",
      ])
    )
  }

  func testOverlongCopyIsTruncatedByUnicodeScalars() throws {
    let title = String(repeating: "a", count: 200)
    let body = String(repeating: "😀", count: 600)

    let parsed = try XCTUnwrap(
      SystemNotificationMessage(arguments: [
        "kind": "lowBattery",
        "title": title,
        "body": body,
      ])
    )

    XCTAssertEqual(parsed.title.unicodeScalars.count, 120)
    XCTAssertEqual(parsed.body.unicodeScalars.count, 500)
    XCTAssertEqual(
      Array(parsed.title.unicodeScalars),
      Array(title.unicodeScalars.prefix(120))
    )
    XCTAssertEqual(
      Array(parsed.body.unicodeScalars),
      Array(body.unicodeScalars.prefix(500))
    )
  }

  // MARK: - Counters and the recent list

  func testPresentCountsEveryEventAndKeepsNewestFirst() {
    let delivery = RecordingDelivery()
    var changes = 0
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false
    service.onDidChange = { changes += 1 }

    for index in 1...3 {
      XCTAssertTrue(service.present(message(title: "提醒 \(index)")))
    }

    XCTAssertEqual(service.unreadCount, 3)
    XCTAssertEqual(service.recent.count, 3)
    XCTAssertEqual(service.recent.first?.title, "提醒 3")
    XCTAssertEqual(service.recent.last?.title, "提醒 1")
    XCTAssertEqual(changes, 3, "every present notifies the presenter once")
  }

  func testTheRecentListIsCappedWhileUnreadKeepsGrowing() {
    let delivery = RecordingDelivery()
    var changes = 0
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false
    service.onDidChange = { changes += 1 }

    for index in 1...25 {
      XCTAssertTrue(service.present(message(title: "提醒 \(index)")))
    }

    XCTAssertEqual(service.unreadCount, 25)
    XCTAssertEqual(service.recent.count, 20)
    XCTAssertEqual(service.recent.first?.title, "提醒 25")
    XCTAssertEqual(service.recent.last?.title, "提醒 6")
    XCTAssertEqual(changes, 25)
  }

  func testAnUndeliveredEventStillCounts() {
    let delivery = RecordingDelivery()
    delivery.result = false
    var changes = 0
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false
    service.onDidChange = { changes += 1 }

    XCTAssertFalse(service.present(message(title: "T")))
    XCTAssertEqual(service.unreadCount, 1)
    XCTAssertEqual(service.recent.count, 1)
    XCTAssertEqual(changes, 1)
  }

  func testMarkAllReadClearsTheBadgeButKeepsTheRecentList() {
    let delivery = RecordingDelivery()
    var changes = 0
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false
    service.onDidChange = { changes += 1 }

    XCTAssertTrue(service.present(message(title: "一")))
    XCTAssertTrue(service.present(message(title: "二")))
    let ids = service.recent.map(\.id)
    let changesBeforeMark = changes

    service.markAllRead()

    XCTAssertEqual(service.unreadCount, 0)
    XCTAssertEqual(service.recent.map(\.id), ids, "the recent list survives")
    XCTAssertEqual(
      changes,
      changesBeforeMark + 1,
      "clearing a non-zero badge must notify the presenter"
    )
  }

  func testTheEventCarriesTheParsedCopy() {
    let delivery = RecordingDelivery()
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false

    XCTAssertTrue(
      service.present(message(kind: "transcriptionDone", title: "转写完成", body: "已生成"))
    )

    XCTAssertEqual(delivery.events.first?.kind, .transcriptionDone)
    XCTAssertEqual(delivery.events.first?.title, "转写完成")
    XCTAssertEqual(delivery.events.first?.body, "已生成")
  }

  // MARK: - Alert sound

  func testTheAlertSoundIsRateLimitedToTwoSeconds() {
    let delivery = RecordingDelivery()
    var clock: TimeInterval = 500
    var plays = 0
    let service = NotificationService(
      delivery: delivery,
      now: { clock },
      makeID: { UUID() },
      playSound: { plays += 1 }
    )

    XCTAssertTrue(service.present(message(title: "一")))
    XCTAssertEqual(plays, 1, "the first alert may sound")

    clock = 501.999
    XCTAssertTrue(service.present(message(title: "二")))
    XCTAssertEqual(plays, 1, "a second alert inside two seconds stays silent")

    clock = 502.0
    XCTAssertTrue(service.present(message(title: "三")))
    XCTAssertEqual(plays, 2, "exactly two seconds later the sound may play again")

    service.soundEnabled = false
    clock = 700
    XCTAssertTrue(service.present(message(title: "四")))
    XCTAssertEqual(plays, 2, "a muted service never plays")
    XCTAssertEqual(service.unreadCount, 4, "muting only affects the sound")
  }

  func testTheSoundGateBoundaries() {
    XCTAssertTrue(
      NotificationSoundGate.shouldPlay(enabled: true, lastPlayedAt: nil, now: 100)
    )
    XCTAssertFalse(
      NotificationSoundGate.shouldPlay(enabled: false, lastPlayedAt: nil, now: 100)
    )
    XCTAssertFalse(
      NotificationSoundGate.shouldPlay(
        enabled: true,
        lastPlayedAt: 100,
        now: 101.999
      )
    )
    XCTAssertTrue(
      NotificationSoundGate.shouldPlay(enabled: true, lastPlayedAt: 100, now: 102)
    )
    XCTAssertFalse(
      NotificationSoundGate.shouldPlay(enabled: true, lastPlayedAt: 100, now: 100)
    )
  }

  func testConstructingTheServiceAndChannelHasNoSideEffects() {
    var plays = 0
    let service = NotificationService(
      delivery: RecordingDelivery(),
      now: { 0 },
      makeID: { UUID() },
      playSound: { plays += 1 }
    )
    _ = SystemNotificationChannel()

    XCTAssertEqual(plays, 0, "construction must not play a sound")
    XCTAssertEqual(service.unreadCount, 0)
    XCTAssertTrue(service.recent.isEmpty)
  }

  // MARK: - Channel dispatch

  func testSendDispatchesToTheService() {
    let delivery = RecordingDelivery()
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false

    let outcome = SystemNotificationChannel.dispatch(
      service: service,
      method: "send",
      arguments: ["kind": "lowBattery", "title": "电量低", "body": "请充电"]
    )

    guard case let .success(value) = outcome else {
      return XCTFail("a valid send must succeed")
    }
    XCTAssertEqual(value as? Bool, true)
    XCTAssertEqual(delivery.events.count, 1)
    XCTAssertEqual(delivery.events.first?.kind, .lowBattery)
    XCTAssertEqual(delivery.events.first?.title, "电量低")
    XCTAssertEqual(service.unreadCount, 1)
  }

  func testAnUndeliveredSendRepliesFalse() {
    let delivery = RecordingDelivery()
    delivery.result = false
    let service = NotificationService(
      delivery: delivery,
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    service.soundEnabled = false

    let outcome = SystemNotificationChannel.dispatch(
      service: service,
      method: "send",
      arguments: ["kind": "recordingDisconnected", "title": "T", "body": "B"]
    )

    guard case let .success(value) = outcome else {
      return XCTFail("a delivered call must still reply")
    }
    XCTAssertEqual(value as? Bool, false)
    XCTAssertEqual(service.unreadCount, 1)
  }

  func testSendRejectsBadArguments() {
    let service = NotificationService(
      delivery: RecordingDelivery(),
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )

    let cases: [Any?] = [
      nil,
      ["kind": "not-a-kind", "title": "T", "body": "B"],
      ["kind": "lowBattery", "title": "T"],
      ["title": "T", "body": "B"],
    ]
    for arguments in cases {
      let outcome = SystemNotificationChannel.dispatch(
        service: service,
        method: "send",
        arguments: arguments
      )
      if case .badArguments = outcome {
        // Expected.
      } else {
        XCTFail("malformed arguments must be rejected: \(String(describing: arguments))")
      }
    }
    XCTAssertEqual(service.unreadCount, 0)
  }

  func testSoundSwitchIsAppliedAndValidated() {
    let service = NotificationService(
      delivery: RecordingDelivery(),
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )
    XCTAssertTrue(service.soundEnabled, "the alert sound defaults on")

    let muted = SystemNotificationChannel.dispatch(
      service: service,
      method: "setSoundEnabled",
      arguments: ["enabled": false]
    )
    guard case let .success(value) = muted else {
      return XCTFail("setSoundEnabled must succeed")
    }
    XCTAssertEqual(value as? Bool, true)
    XCTAssertFalse(service.soundEnabled)

    let enabled = SystemNotificationChannel.dispatch(
      service: service,
      method: "setSoundEnabled",
      arguments: ["enabled": true]
    )
    guard case let .success(reply) = enabled else {
      return XCTFail("setSoundEnabled must succeed")
    }
    XCTAssertEqual(reply as? Bool, true)
    XCTAssertTrue(service.soundEnabled)

    let rejected = SystemNotificationChannel.dispatch(
      service: service,
      method: "setSoundEnabled",
      arguments: ["enabled": "no"]
    )
    if case .badArguments = rejected {
      // Expected.
    } else {
      XCTFail("a non-bool must be rejected")
    }
    XCTAssertTrue(service.soundEnabled, "a rejected call leaves the value alone")
  }

  func testUnknownMethodsAreNotImplemented() {
    let service = NotificationService(
      delivery: RecordingDelivery(),
      now: { 1_000 },
      makeID: { UUID() },
      playSound: {}
    )

    let outcome = SystemNotificationChannel.dispatch(
      service: service,
      method: "bogus",
      arguments: nil
    )

    if case .notImplemented = outcome {
      // Expected.
    } else {
      XCTFail("an unknown method must report not implemented")
    }
  }
}
