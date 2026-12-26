import Foundation
import XCTest

@testable import Soundcore_Manager

/// Controllable radio double for `BleCentralService`. It records every call
/// and never touches CoreBluetooth, so no central manager or permission prompt
/// can be triggered.
private final class BleTestRadio: BleRadio {
  struct NotifyCall: Equatable {
    let ref: BleCharacteristicRef
    let enabled: Bool
  }

  struct WriteCall: Equatable {
    let ref: BleCharacteristicRef
    let value: Data
    let withoutResponse: Bool
  }

  struct MaxWriteLengthCall: Equatable {
    let remoteId: String
    let withoutResponse: Bool
  }

  weak var eventSink: BleRadioEventSink?
  var state: BleAdapterState

  var connectHandler: (String) -> Bool = { _ in true }
  var maximumWriteLengthHandler: (String, Bool) -> Int = { _, _ in 512 }
  var canSendWithoutResponseHandler: (String) -> Bool = { _ in true }
  var systemDevicesHandler: (String) -> [String] = { _ in [] }
  var writeHandler: ((WriteCall) -> Void)?

  private(set) var startScanCalls: [Bool] = []
  private(set) var stopScanCount = 0
  private(set) var connectCalls: [String] = []
  private(set) var cancelConnectionCalls: [String] = []
  private(set) var discoverServicesCalls: [String] = []
  private(set) var setNotifyCalls: [NotifyCall] = []
  private(set) var writeCalls: [WriteCall] = []
  private(set) var maximumWriteLengthCalls: [MaxWriteLengthCall] = []
  private(set) var canSendCalls: [String] = []
  private(set) var systemConnectedCalls: [String] = []

  init(state: BleAdapterState = .on) {
    self.state = state
  }

  func startScan(allowDuplicates: Bool) {
    startScanCalls.append(allowDuplicates)
  }

  func stopScan() {
    stopScanCount += 1
  }

  @discardableResult
  func connect(remoteId: String) -> Bool {
    connectCalls.append(remoteId)
    return connectHandler(remoteId)
  }

  func cancelConnection(remoteId: String) {
    cancelConnectionCalls.append(remoteId)
  }

  func discoverServices(remoteId: String) {
    discoverServicesCalls.append(remoteId)
  }

  func setNotify(_ ref: BleCharacteristicRef, enabled: Bool) {
    setNotifyCalls.append(NotifyCall(ref: ref, enabled: enabled))
  }

  func write(_ ref: BleCharacteristicRef, value: Data, withoutResponse: Bool) {
    let call = WriteCall(ref: ref, value: value, withoutResponse: withoutResponse)
    writeCalls.append(call)
    writeHandler?(call)
  }

  func maximumWriteLength(remoteId: String, withoutResponse: Bool) -> Int {
    maximumWriteLengthCalls.append(
      MaxWriteLengthCall(remoteId: remoteId, withoutResponse: withoutResponse)
    )
    return maximumWriteLengthHandler(remoteId, withoutResponse)
  }

  func canSendWriteWithoutResponse(remoteId: String) -> Bool {
    canSendCalls.append(remoteId)
    return canSendWithoutResponseHandler(remoteId)
  }

  func systemConnectedRemoteIds(serviceUuid: String) -> [String] {
    systemConnectedCalls.append(serviceUuid)
    return systemDevicesHandler(serviceUuid)
  }
}

private final class BleCompletionBox<T> {
  var values: [T] = []
}

/// Owns one serial queue, fake radio and service. State is confined to the
/// queue exactly like production; test bodies call onto it synchronously for
/// deterministic ordering.
private final class BleServiceHarness {
  struct ScheduledTimeout {
    let milliseconds: Int
    let work: DispatchWorkItem
  }

  private final class TimeoutBox {
    var entries: [ScheduledTimeout] = []
  }

  let queue: DispatchQueue
  let radio: BleTestRadio
  let service: BleCentralService
  var events: [BleCentralEvent] = []
  var batches: [[BleNotification]] = []
  private let timeoutBox: TimeoutBox

  init(
    initialState: BleAdapterState = .on,
    captureNotifications: Bool = true,
    notificationEpochProvider: BleCentralService.NotificationEpochProvider? = nil
  ) {
    let queue = DispatchQueue(label: "ble.service.tests.\(UUID().uuidString)")
    let radio = BleTestRadio(state: initialState)
    let timeoutBox = TimeoutBox()
    self.queue = queue
    self.radio = radio
    self.timeoutBox = timeoutBox
    let service = queue.sync {
      BleCentralService(
        queue: queue,
        radio: radio,
        notificationEpochProvider: notificationEpochProvider,
        timeoutScheduler: { work, milliseconds in
          timeoutBox.entries.append(
            ScheduledTimeout(milliseconds: milliseconds, work: work)
          )
        }
      )
    }
    self.service = service
    service.onEvent = { [weak self] event in
      self?.events.append(event)
    }
    if captureNotifications {
      service.onNotifications = { [weak self] batch in
        self?.batches.append(batch)
      }
    }
  }

  @discardableResult
  func onQueue<T>(_ work: () throws -> T) rethrows -> T {
    try queue.sync(execute: work)
  }

  func drain() {
    queue.sync {}
  }

  func snapshot() -> BleCentralSnapshot {
    service.debugSnapshot()
  }

  func eventsSnapshot() -> [BleCentralEvent] {
    queue.sync { events }
  }

  func batchesSnapshot() -> [[BleNotification]] {
    queue.sync { batches }
  }

  func resetEvents() {
    queue.sync { events.removeAll() }
  }

  func resetBatches() {
    queue.sync { batches.removeAll() }
  }

  /// Timeout work items scheduled so far, with their requested delays. Must be
  /// called on `queue` or through `onQueue`.
  func scheduledTimeouts() -> [ScheduledTimeout] {
    timeoutBox.entries
  }

  func pendingTimeoutMilliseconds() -> [Int] {
    queue.sync { timeoutBox.entries.map { $0.milliseconds } }
  }

  func pendingTimeoutCancelled() -> [Bool] {
    queue.sync { timeoutBox.entries.map { $0.work.isCancelled } }
  }

  /// Fires every non-cancelled manually scheduled timeout in schedule order.
  /// Runs on the BLE queue so timeout handlers execute like real queue work.
  func fireTimeouts() {
    queue.sync {
      let entries = timeoutBox.entries
      timeoutBox.entries.removeAll()
      for entry in entries where !entry.work.isCancelled {
        entry.work.perform()
      }
    }
  }

  func request<T>(
    _ invoke: (@escaping (Result<T, BleCentralError>) -> Void) -> Void
  ) -> Result<T, BleCentralError>? {
    queue.sync {
      var captured: Result<T, BleCentralError>?
      invoke { captured = $0 }
      return captured
    }
  }

  func waitUntil(
    timeout: TimeInterval = 2,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ predicate: () -> Bool
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if predicate() { return }
      RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
    if !predicate() {
      XCTFail("condition not met within \(timeout) s", file: file, line: line)
    }
  }
}

/// Behavioral contract of the BLE state machine: adapter transitions, scan
/// rounds and dedup, connection generations/timeouts/cancellation, GATT
/// discovery, notifications, writes, and shutdown cleanup. Every test drives a
/// fake radio on a dedicated serial queue; nothing here creates CoreBluetooth
/// objects or touches hardware.
final class BleCentralServiceTests: XCTestCase {
  // MARK: - Fixtures

  private let deviceId = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
  private let otherId = "11111111-2222-3333-4444-555555555555"
  private let serviceUuid = "00007777-0000-1000-8000-00805f9b34fb"
  private let secondaryServiceUuid = "0000ffff-0000-1000-8000-00805f9b34fb"
  private let writeCharUuid = "00008888-0000-1000-8000-00805f9b34fb"
  private let notifyCharUuid = "00009999-0000-1000-8000-00805f9b34fb"
  private let indicateCharUuid = "0000aaaa-0000-1000-8000-00805f9b34fb"
  private let readCharUuid = "0000bbbb-0000-1000-8000-00805f9b34fb"
  private let unknownCharUuid = "0000cccc-0000-1000-8000-00805f9b34fb"

  private var standardServices: [BleServiceInfo] {
    [
      BleServiceInfo(
        uuid: serviceUuid,
        primary: true,
        characteristics: [
          BleCharacteristicInfo(
            uuid: writeCharUuid,
            properties: BleCharacteristicProperties(
              read: true,
              write: true,
              writeWithoutResponse: true
            )
          ),
          BleCharacteristicInfo(
            uuid: notifyCharUuid,
            properties: BleCharacteristicProperties(notify: true)
          ),
          BleCharacteristicInfo(
            uuid: indicateCharUuid,
            properties: BleCharacteristicProperties(indicate: true)
          ),
          BleCharacteristicInfo(
            uuid: readCharUuid,
            properties: BleCharacteristicProperties(read: true)
          ),
        ]
      ),
      BleServiceInfo(
        uuid: secondaryServiceUuid,
        primary: false,
        characteristics: [
          BleCharacteristicInfo(
            uuid: "0000dddd-0000-1000-8000-00805f9b34fb",
            properties: BleCharacteristicProperties(read: true)
          )
        ]
      ),
    ]
  }

  private func ref(_ characteristicUuid: String, remoteId: String? = nil) -> BleCharacteristicRef {
    BleCharacteristicRef(
      remoteId: remoteId ?? deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: characteristicUuid
    )
  }

  private func advertisement(
    remoteId: String? = nil,
    platformName: String? = "Peripheral",
    advName: String? = "soundcore Work",
    connectable: Bool = true,
    rssi: Int = -50,
    txPowerLevel: Int? = nil,
    manufacturerData: Data? = Data([0x01, 0x02]),
    serviceUuids: [String]? = nil,
    serviceData: [String: Data] = [:]
  ) -> BleAdvertisement {
    BleAdvertisement(
      remoteId: remoteId ?? deviceId,
      platformName: platformName,
      advName: advName,
      connectable: connectable,
      rssi: rssi,
      txPowerLevel: txPowerLevel,
      manufacturerData: manufacturerData,
      serviceUuids: serviceUuids ?? [serviceUuid],
      serviceData: serviceData
    )
  }

  // MARK: - Assertion helpers

  private func assertSuccessBool(
    _ result: Result<Bool, BleCentralError>?,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let result = result else {
      XCTFail("expected success, completion did not fire", file: file, line: line)
      return
    }
    switch result {
    case .failure(let error):
      XCTFail(
        "expected success, got \(error.code): \(error.message)",
        file: file,
        line: line
      )
    case .success(let value):
      XCTAssertTrue(value, file: file, line: line)
    }
  }

  private func assertFailure<T>(
    _ result: Result<T, BleCentralError>?,
    code: String,
    messageContains: String? = nil,
    messageEquals: String? = nil,
    details: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let result = result else {
      XCTFail("expected failure \(code), completion did not fire", file: file, line: line)
      return
    }
    switch result {
    case .success:
      XCTFail("expected failure \(code), got success", file: file, line: line)
    case .failure(let error):
      XCTAssertEqual(error.code, code, file: file, line: line)
      if let messageEquals = messageEquals {
        XCTAssertEqual(error.message, messageEquals, file: file, line: line)
      }
      if let messageContains = messageContains {
        XCTAssertTrue(
          error.message.contains(messageContains),
          "message '\(error.message)' must contain '\(messageContains)'",
          file: file,
          line: line
        )
      }
      if let details = details {
        XCTAssertEqual(error.details, details, file: file, line: line)
      }
    }
  }

  private func waitForCompletion<T>(
    _ box: BleCompletionBox<T>,
    in harness: BleServiceHarness,
    timeout: TimeInterval = 2,
    file: StaticString = #filePath,
    line: UInt = #line
  ) -> [T] {
    harness.waitUntil(timeout: timeout, file: file, line: line) {
      harness.onQueue { !box.values.isEmpty }
    }
    return harness.onQueue { box.values }
  }

  // MARK: - Request helpers

  @discardableResult
  private func startScan(
    _ h: BleServiceHarness,
    timeoutMs: Int? = nil,
    allowDuplicates: Bool = true
  ) -> Result<Bool, BleCentralError>? {
    h.request { completion in
      h.service.startScan(
        timeoutMs: timeoutMs,
        allowDuplicates: allowDuplicates,
        completion: completion
      )
    }
  }

  @discardableResult
  private func stopScan(_ h: BleServiceHarness) -> Result<Bool, BleCentralError>? {
    h.request { completion in
      h.service.stopScan(completion: completion)
    }
  }

  private func connect(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    timeoutMs: Int = 5_000,
    completion: @escaping (Result<Bool, BleCentralError>) -> Void
  ) {
    let id = remoteId ?? deviceId
    h.onQueue {
      h.service.connect(remoteId: id, timeoutMs: timeoutMs, completion: completion)
    }
  }

  private func setNotify(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    serviceUuid: String? = nil,
    characteristicUuid: String? = nil,
    enable: Bool = true,
    timeoutMs: Int = 5_000,
    completion: @escaping (Result<Bool, BleCentralError>) -> Void
  ) {
    let id = remoteId ?? deviceId
    let service = serviceUuid ?? self.serviceUuid
    let characteristic = characteristicUuid ?? notifyCharUuid
    h.onQueue {
      h.service.setNotifyValue(
        remoteId: id,
        serviceUuid: service,
        characteristicUuid: characteristic,
        enable: enable,
        timeoutMs: timeoutMs,
        completion: completion
      )
    }
  }

  private func discover(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    timeoutMs: Int = 5_000,
    completion: @escaping (Result<BleDiscoveredServices, BleCentralError>) -> Void
  ) {
    let id = remoteId ?? deviceId
    h.onQueue {
      h.service.discoverServices(
        remoteId: id,
        timeoutMs: timeoutMs,
        completion: completion
      )
    }
  }

  private func write(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    serviceUuid: String? = nil,
    characteristicUuid: String? = nil,
    value: Data,
    withoutResponse: Bool,
    timeoutMs: Int = 5_000,
    completion: @escaping (Result<Bool, BleCentralError>) -> Void
  ) {
    let id = remoteId ?? deviceId
    let service = serviceUuid ?? self.serviceUuid
    let characteristic = characteristicUuid ?? writeCharUuid
    h.onQueue {
      h.service.writeCharacteristic(
        remoteId: id,
        serviceUuid: service,
        characteristicUuid: characteristic,
        value: value,
        withoutResponse: withoutResponse,
        timeoutMs: timeoutMs,
        completion: completion
      )
    }
  }

  private func connectedSession(
    _ h: BleServiceHarness,
    remoteId: String? = nil
  ) {
    let id = remoteId ?? deviceId
    let result = h.request { completion in
      h.service.connect(remoteId: id, timeoutMs: 5_000, completion: completion)
    }
    guard let result = result, case .success = result else {
      XCTFail("fixture connect must succeed")
      return
    }
    h.onQueue { h.service.radioDidConnect(remoteId: id) }
  }

  private func discoverTree(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    services: [BleServiceInfo]? = nil
  ) {
    let id = remoteId ?? deviceId
    let tree = services ?? standardServices
    h.onQueue {
      var captured: Result<BleDiscoveredServices, BleCentralError>?
      h.service.discoverServices(remoteId: id, timeoutMs: 5_000) {
        captured = $0
      }
      h.service.radioDidDiscoverServices(
        remoteId: id,
        services: tree,
        error: nil
      )
      if let captured = captured, case let .failure(error) = captured {
        XCTFail("fixture discoverServices failed: \(error.code) \(error.message)")
      }
    }
  }

  private func readySession(
    _ h: BleServiceHarness,
    remoteId: String? = nil
  ) {
    connectedSession(h, remoteId: remoteId)
    discoverTree(h, remoteId: remoteId)
  }

  @discardableResult
  private func enableNotifications(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    characteristicUuid: String? = nil
  ) -> Result<Bool, BleCentralError>? {
    let id = remoteId ?? deviceId
    let service = serviceUuid
    let characteristic = characteristicUuid ?? notifyCharUuid
    return h.onQueue {
      var captured: Result<Bool, BleCentralError>?
      h.service.setNotifyValue(
        remoteId: id,
        serviceUuid: service,
        characteristicUuid: characteristic,
        enable: true,
        timeoutMs: 5_000
      ) {
        captured = $0
      }
      h.service.radioDidUpdateNotificationState(
        BleCharacteristicRef(
          remoteId: id,
          serviceUuid: service,
          characteristicUuid: characteristic
        ),
        isNotifying: true,
        error: nil
      )
      return captured
    }
  }

  @discardableResult
  private func disableNotifications(
    _ h: BleServiceHarness,
    remoteId: String? = nil,
    characteristicUuid: String? = nil
  ) -> Result<Bool, BleCentralError>? {
    let id = remoteId ?? deviceId
    let service = serviceUuid
    let characteristic = characteristicUuid ?? notifyCharUuid
    return h.onQueue {
      var captured: Result<Bool, BleCentralError>?
      h.service.setNotifyValue(
        remoteId: id,
        serviceUuid: service,
        characteristicUuid: characteristic,
        enable: false,
        timeoutMs: 5_000
      ) {
        captured = $0
      }
      h.service.radioDidUpdateNotificationState(
        BleCharacteristicRef(
          remoteId: id,
          serviceUuid: service,
          characteristicUuid: characteristic
        ),
        isNotifying: false,
        error: nil
      )
      return captured
    }
  }

  // MARK: - Adapter state

  func testInitialAdapterStateComesFromTheRadio() {
    let h = BleServiceHarness(initialState: .off)
    let state = h.onQueue { () -> BleAdapterState? in
      var captured: BleAdapterState?
      h.service.getAdapterState { captured = $0 }
      return captured
    }
    XCTAssertEqual(state, .off)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertTrue(h.onQueue { h.radio.eventSink === h.service })
  }

  func testPoweredOnStateIsPublishedWithoutTouchingScanOrSessions() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(startScan(h))
    h.resetEvents()

    h.onQueue { h.service.radioDidUpdateState(.on) }

    XCTAssertEqual(h.eventsSnapshot(), [.adapterStateChanged(.on)])
    XCTAssertEqual(h.radio.stopScanCount, 0)
    XCTAssertTrue(h.snapshot().isScanning)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
  }

  func testNonPoweredOnStateStopsScanFailsPendingAndDisconnectsSessions() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    let notifyRef = ref(notifyCharUuid)
    XCTAssertTrue(h.snapshot().notifyingRefs.contains(notifyRef))

    assertSuccessBool(startScan(h))
    let otherConnect = h.request { completion in
      h.service.connect(remoteId: otherId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(otherConnect)
    h.radio.canSendWithoutResponseHandler = { _ in false }

    let discoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { discoveryBox.values.append($0) }
    let notifyBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: indicateCharUuid, enable: true) {
      notifyBox.values.append($0)
    }
    let writeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false) {
      writeBox.values.append($0)
    }
    let noResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x02]), withoutResponse: true) {
      noResponseBox.values.append($0)
    }
    XCTAssertEqual(h.snapshot().pendingOperationCount, 4)
    h.resetEvents()

    h.onQueue { h.service.radioDidUpdateState(.off) }

    XCTAssertEqual(h.onQueue { discoveryBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { notifyBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { writeBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { noResponseBox.values.count }, 1)
    assertFailure(
      h.onQueue { discoveryBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      h.onQueue { notifyBox.values.first },
      code: "setNotifyValue",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      h.onQueue { writeBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      h.onQueue { noResponseBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertEqual(h.eventsSnapshot(), [
      .scanStateChanged(isScanning: false, scanId: 1),
      .disconnected(remoteId: otherId),
      .disconnected(remoteId: deviceId),
      .adapterStateChanged(.off),
    ])
    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [otherId, deviceId])

    let snapshot = h.snapshot()
    XCTAssertEqual(snapshot.adapterState, .off)
    XCTAssertFalse(snapshot.isScanning)
    XCTAssertEqual(snapshot.scanId, 1)
    XCTAssertTrue(snapshot.sessionPhases.isEmpty)
    XCTAssertTrue(snapshot.connectedRemoteIds.isEmpty)
    XCTAssertTrue(snapshot.notifyingRefs.isEmpty)
    XCTAssertEqual(snapshot.pendingOperationCount, 0)

    // Late callbacks after the teardown cannot resurrect the retired peers.
    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: nil, description: nil)
      h.service.radioDidConnect(remoteId: deviceId)
    }
    XCTAssertEqual(h.eventsSnapshot().count, 4)
  }

  func testEveryNonOnAdapterStateStopsScanningAndPublishesBeforeTheState() {
    let states: [BleAdapterState] = [
      .unknown,
      .unavailable,
      .unauthorized,
      .turningOn,
      .turningOff,
      .off,
    ]
    for state in states {
      let h = BleServiceHarness()
      assertSuccessBool(startScan(h))
      connectedSession(h)
      h.resetEvents()

      h.onQueue { h.service.radioDidUpdateState(state) }

      XCTAssertEqual(
        h.eventsSnapshot(),
        [
          .scanStateChanged(isScanning: false, scanId: 1),
          .disconnected(remoteId: deviceId),
          .adapterStateChanged(state),
        ],
        "state \(state.rawValue)"
      )
      XCTAssertEqual(h.snapshot().adapterState, state)
      XCTAssertFalse(h.snapshot().isScanning)
      XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
    }
  }

  func testAdapterOffWhileIdleEmitsOnlyTheStateChange() {
    let h = BleServiceHarness()
    h.onQueue { h.service.radioDidUpdateState(.off) }
    XCTAssertEqual(h.eventsSnapshot(), [.adapterStateChanged(.off)])
    XCTAssertEqual(h.radio.stopScanCount, 0)
    XCTAssertTrue(h.onQueue { h.radio.cancelConnectionCalls.isEmpty })
    XCTAssertEqual(h.snapshot().adapterState, .off)
  }

  func testRecoveringPowerDoesNotRestartScanning() {
    let h = BleServiceHarness()
    assertSuccessBool(startScan(h))
    h.onQueue { h.service.radioDidUpdateState(.off) }
    h.resetEvents()

    h.onQueue { h.service.radioDidUpdateState(.on) }

    XCTAssertEqual(h.eventsSnapshot(), [.adapterStateChanged(.on)])
    XCTAssertFalse(h.snapshot().isScanning)
    XCTAssertEqual(h.radio.startScanCalls, [true])
    XCTAssertEqual(h.radio.stopScanCount, 1)
  }

  // MARK: - Scanning

  func testStartScanIncrementsScanIdAndEmitsBeforeReplyAndResults() {
    let h = BleServiceHarness()
    var order: [String] = []
    var firstResult: Result<Bool, BleCentralError>?
    var secondResult: Result<Bool, BleCentralError>?

    h.onQueue {
      h.service.onEvent = { event in
        order.append("event:\(event.methodName)")
        h.events.append(event)
      }
      h.service.startScan(timeoutMs: nil, allowDuplicates: true) { result in
        firstResult = result
        order.append("completion")
      }
      XCTAssertEqual(order, ["event:scanStateChanged", "completion"])
    }

    assertSuccessBool(firstResult)
    XCTAssertEqual(h.snapshot().scanId, 1)
    XCTAssertTrue(h.snapshot().isScanning)
    XCTAssertEqual(h.radio.startScanCalls, [true])
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanStateChanged(isScanning: true, scanId: 1)]
    )

    let firstAd = advertisement(rssi: -45)
    h.onQueue { h.service.radioDidDiscover(firstAd) }
    XCTAssertEqual(order, [
      "event:scanStateChanged",
      "completion",
      "event:scanResult",
    ])

    h.onQueue {
      h.service.startScan(timeoutMs: nil, allowDuplicates: false) { result in
        secondResult = result
        order.append("completion-2")
      }
      XCTAssertEqual(order, [
        "event:scanStateChanged",
        "completion",
        "event:scanResult",
        "event:scanStateChanged",
        "completion-2",
      ])
    }

    assertSuccessBool(secondResult)
    XCTAssertEqual(h.snapshot().scanId, 2)
    XCTAssertEqual(h.radio.startScanCalls, [true, false])
    XCTAssertEqual(h.eventsSnapshot(), [
      .scanStateChanged(isScanning: true, scanId: 1),
      .scanResult(scanId: 1, advertisement: firstAd),
      .scanStateChanged(isScanning: true, scanId: 2),
    ])
  }

  func testStartScanRejectsPoweredOffAdapterAndNegativeTimeout() {
    let off = BleServiceHarness(initialState: .off)
    assertFailure(
      startScan(off),
      code: "startScan",
      messageContains: "bluetooth must be turned on"
    )
    XCTAssertTrue(off.radio.startScanCalls.isEmpty)
    XCTAssertTrue(off.eventsSnapshot().isEmpty)
    XCTAssertEqual(off.snapshot().scanId, 0)

    let h = BleServiceHarness()
    assertFailure(
      startScan(h, timeoutMs: -1),
      code: "bad_args",
      messageEquals: "invalid arguments"
    )
    XCTAssertTrue(h.radio.startScanCalls.isEmpty)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertEqual(h.snapshot().scanId, 0)
  }

  func testStopScanStopsRadioPublishesBeforeReplyAndIsIdempotent() {
    let h = BleServiceHarness()
    assertSuccessBool(startScan(h))
    h.resetEvents()

    var outcome: Result<Bool, BleCentralError>?
    var eventCountAtReply = -1
    h.onQueue {
      h.service.stopScan { result in
        eventCountAtReply = h.events.count
        outcome = result
      }
    }
    assertSuccessBool(outcome)
    XCTAssertEqual(eventCountAtReply, 1)
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanStateChanged(isScanning: false, scanId: 1)]
    )
    XCTAssertEqual(h.radio.stopScanCount, 1)
    let snapshot = h.snapshot()
    XCTAssertFalse(snapshot.isScanning)
    XCTAssertEqual(snapshot.scanId, 1)

    assertSuccessBool(stopScan(h))
    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertEqual(h.eventsSnapshot().count, 1)
  }

  func testStopScanCancelsThePendingScanTimeout() {
    let h = BleServiceHarness()
    assertSuccessBool(startScan(h, timeoutMs: 60, allowDuplicates: true))
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [60])
    h.resetEvents()
    assertSuccessBool(stopScan(h))
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanStateChanged(isScanning: false, scanId: 1)]
    )
    XCTAssertEqual(h.pendingTimeoutCancelled(), [true])

    h.fireTimeouts()

    XCTAssertEqual(h.eventsSnapshot().count, 1)
    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertFalse(h.snapshot().isScanning)
  }

  func testStartingASecondScanCancelsThePreviousTimeout() {
    let h = BleServiceHarness()
    assertSuccessBool(startScan(h, timeoutMs: 60, allowDuplicates: true))
    assertSuccessBool(startScan(h, timeoutMs: nil, allowDuplicates: true))
    XCTAssertEqual(h.snapshot().scanId, 2)
    XCTAssertEqual(h.pendingTimeoutCancelled(), [true])
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [60])
    h.resetEvents()

    h.fireTimeouts()

    XCTAssertTrue(h.snapshot().isScanning)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertEqual(h.radio.stopScanCount, 0)
    XCTAssertEqual(h.radio.startScanCalls, [true, true])
  }

  func testScanTimeoutStopsScanningAndPublishesScanState() {
    let h = BleServiceHarness()
    assertSuccessBool(startScan(h, timeoutMs: 40, allowDuplicates: true))
    XCTAssertTrue(h.snapshot().isScanning)
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [40])
    h.resetEvents()

    h.fireTimeouts()

    XCTAssertFalse(h.snapshot().isScanning)
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanStateChanged(isScanning: false, scanId: 1)]
    )
    XCTAssertEqual(h.radio.stopScanCount, 1)
    let eventCount = h.eventsSnapshot().count
    h.onQueue { h.service.radioDidDiscover(advertisement()) }
    XCTAssertEqual(
      h.eventsSnapshot().count,
      eventCount,
      "results after the timeout are dropped"
    )
  }

  func testScanDedupForwardsFirstFrameAndRateLimitsRssiOnlyRefreshes() {
    let h = BleServiceHarness()
    var now: UInt64 = 1_000_000_000
    h.onQueue { h.service.scanClock = { now } }
    assertSuccessBool(startScan(h))
    h.resetEvents()

    let first = advertisement(rssi: -50)
    h.onQueue { h.service.radioDidDiscover(first) }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanResult(scanId: 1, advertisement: first)]
    )

    h.onQueue { h.service.radioDidDiscover(advertisement(rssi: -60)) }
    XCTAssertEqual(h.eventsSnapshot().count, 1)

    h.onQueue { now += BleCentralService.scanRSSIRefreshNanos - 1 }
    h.onQueue { h.service.radioDidDiscover(advertisement(rssi: -61)) }
    XCTAssertEqual(h.eventsSnapshot().count, 1)

    h.onQueue { now += 1 }
    let refreshed = advertisement(rssi: -62)
    h.onQueue { h.service.radioDidDiscover(refreshed) }
    XCTAssertEqual(h.eventsSnapshot(), [
      .scanResult(scanId: 1, advertisement: first),
      .scanResult(scanId: 1, advertisement: refreshed),
    ])

    h.onQueue { h.service.radioDidDiscover(advertisement(rssi: -63)) }
    XCTAssertEqual(h.eventsSnapshot().count, 2)
  }

  func testScanDedupForwardsImmediateContentChanges() {
    let h = BleServiceHarness()
    let now: UInt64 = 5_000_000_000
    h.onQueue { h.service.scanClock = { now } }
    assertSuccessBool(startScan(h))
    h.resetEvents()

    let manufacturerA: Data? = Data([0x01, 0x02])
    let manufacturerB = Data([0x01, 0x03])
    let base = BleAdvertisement(
      remoteId: deviceId,
      platformName: "platform-a",
      advName: "name-a",
      connectable: true,
      rssi: -40,
      txPowerLevel: 1,
      manufacturerData: manufacturerA,
      serviceUuids: ["7777"],
      serviceData: ["7777": Data([0x01])]
    )
    var expected: [BleCentralEvent] = []
    h.onQueue { h.service.radioDidDiscover(base) }
    expected.append(.scanResult(scanId: 1, advertisement: base))

    let variants: [BleAdvertisement] = [
      BleAdvertisement(
        remoteId: deviceId,
        platformName: "platform-a",
        advName: "name-b",
        connectable: true,
        rssi: -40,
        txPowerLevel: 1,
        manufacturerData: manufacturerA,
        serviceUuids: ["7777"],
        serviceData: ["7777": Data([0x01])]
      ),
      BleAdvertisement(
        remoteId: deviceId,
        platformName: "platform-a",
        advName: "name-b",
        connectable: false,
        rssi: -40,
        txPowerLevel: 1,
        manufacturerData: manufacturerA,
        serviceUuids: ["7777"],
        serviceData: ["7777": Data([0x01])]
      ),
      BleAdvertisement(
        remoteId: deviceId,
        platformName: "platform-a",
        advName: "name-b",
        connectable: false,
        rssi: -40,
        txPowerLevel: 1,
        manufacturerData: manufacturerB,
        serviceUuids: ["7777"],
        serviceData: ["7777": Data([0x01])]
      ),
      BleAdvertisement(
        remoteId: deviceId,
        platformName: "platform-a",
        advName: "name-b",
        connectable: false,
        rssi: -40,
        txPowerLevel: 1,
        manufacturerData: manufacturerB,
        serviceUuids: ["7777", "180d"],
        serviceData: ["7777": Data([0x01])]
      ),
      BleAdvertisement(
        remoteId: deviceId,
        platformName: "platform-a",
        advName: "name-b",
        connectable: false,
        rssi: -40,
        txPowerLevel: 1,
        manufacturerData: manufacturerB,
        serviceUuids: ["7777", "180d"],
        serviceData: ["7777": Data([0x01, 0x02])]
      ),
    ]

    for variant in variants {
      h.onQueue { h.service.radioDidDiscover(variant) }
      expected.append(.scanResult(scanId: 1, advertisement: variant))
      XCTAssertEqual(h.eventsSnapshot(), expected)
    }

    let count = expected.count
    let platformNameOnly = BleAdvertisement(
      remoteId: deviceId,
      platformName: "platform-b",
      advName: "name-b",
      connectable: false,
      rssi: -40,
      txPowerLevel: 1,
      manufacturerData: manufacturerB,
      serviceUuids: ["7777", "180d"],
      serviceData: ["7777": Data([0x01, 0x02])]
    )
    h.onQueue { h.service.radioDidDiscover(platformNameOnly) }
    XCTAssertEqual(
      h.eventsSnapshot().count,
      count,
      "platform name alone is not advertised content"
    )
  }

  func testScanDedupResetsPerRoundAndIgnoresResultsOutsideScanning() {
    let h = BleServiceHarness()
    let now: UInt64 = 3_000_000_000
    h.onQueue { h.service.scanClock = { now } }
    let ad = advertisement(rssi: -50)

    h.onQueue { h.service.radioDidDiscover(ad) }
    XCTAssertTrue(
      h.eventsSnapshot().isEmpty,
      "results before startScan are dropped"
    )

    assertSuccessBool(startScan(h))
    h.resetEvents()
    h.onQueue { h.service.radioDidDiscover(ad) }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanResult(scanId: 1, advertisement: ad)]
    )

    assertSuccessBool(stopScan(h))
    h.resetEvents()
    h.onQueue { h.service.radioDidDiscover(ad) }
    XCTAssertTrue(
      h.eventsSnapshot().isEmpty,
      "results after stopScan are dropped"
    )

    assertSuccessBool(startScan(h))
    XCTAssertEqual(h.snapshot().scanId, 2)
    h.resetEvents()
    h.onQueue { h.service.radioDidDiscover(ad) }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanResult(scanId: 2, advertisement: ad)]
    )
  }

  func testScanDedupCapacityEvictsTheOldestEntry() {
    XCTAssertEqual(BleCentralService.scanDedupCapacity, 2048)
    let h = BleServiceHarness()
    let now: UInt64 = 9_000_000_000
    h.onQueue { h.service.scanClock = { now } }
    assertSuccessBool(startScan(h))
    h.resetEvents()

    let capacity = BleCentralService.scanDedupCapacity
    func remoteId(_ index: Int) -> String {
      String(format: "00000000-0000-1000-8000-%012X", index)
    }

    h.onQueue {
      for index in 0...capacity {
        let ad = BleAdvertisement(
          remoteId: remoteId(index),
          advName: "A",
          connectable: true,
          rssi: -50
        )
        h.service.radioDidDiscover(ad)
      }
    }
    XCTAssertEqual(h.eventsSnapshot().count, capacity + 1)
    h.resetEvents()

    let newest = BleAdvertisement(
      remoteId: remoteId(capacity),
      advName: "A",
      connectable: true,
      rssi: -50
    )
    h.onQueue { h.service.radioDidDiscover(newest) }
    XCTAssertTrue(
      h.eventsSnapshot().isEmpty,
      "a retained entry is still rate limited"
    )

    let oldest = BleAdvertisement(
      remoteId: remoteId(0),
      advName: "A",
      connectable: true,
      rssi: -50
    )
    h.onQueue { h.service.radioDidDiscover(oldest) }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.scanResult(scanId: 1, advertisement: oldest)],
      "the evicted oldest entry is forwarded as a first frame"
    )
  }

  // MARK: - System devices

  func testGetSystemDevicesNormalizesServicesDeduplicatesAndCanonicalizesIds() {
    let h = BleServiceHarness()
    let service = serviceUuid
    let otherService = "0000180d-0000-1000-8000-00805f9b34fb"
    let id = deviceId
    let other = otherId
    let third = "33333333-4444-5555-6666-777777777777"
    h.radio.systemDevicesHandler = { uuid in
      switch uuid {
      case service:
        return [id.lowercased(), "11111111222233334444555555555555"]
      case otherService:
        return [id, "33333333444455556666777777777777"]
      default:
        return []
      }
    }

    let outcome = h.request { completion in
      h.service.getSystemDevices(
        withServices: ["7777", "180D"],
        completion: completion
      )
    }
    if let outcome = outcome, case let .success(ids) = outcome {
      XCTAssertEqual(ids, [deviceId, other, third])
    } else {
      XCTFail("expected the normalized system device list")
    }
    XCTAssertEqual(
      h.onQueue { h.radio.systemConnectedCalls },
      [serviceUuid, otherService]
    )
  }

  func testGetSystemDevicesRejectsMalformedUuidAndPoweredOffAdapter() {
    let h = BleServiceHarness()
    let malformed = h.request { completion in
      h.service.getSystemDevices(
        withServices: ["not-a-uuid"],
        completion: completion
      )
    }
    assertFailure(
      malformed,
      code: "bad_args",
      messageEquals: "invalid arguments"
    )
    XCTAssertTrue(h.onQueue { h.radio.systemConnectedCalls }.isEmpty)

    let off = BleServiceHarness(initialState: .off)
    let offOutcome = off.request { completion in
      off.service.getSystemDevices(
        withServices: [serviceUuid],
        completion: completion
      )
    }
    assertFailure(
      offOutcome,
      code: "getSystemDevices",
      messageContains: "bluetooth must be turned on"
    )
    XCTAssertTrue(off.onQueue { off.radio.systemConnectedCalls }.isEmpty)
  }

  // MARK: - Connections

  func testConnectRejectsMalformedIdInvalidTimeoutPoweredOffAndUnknownIds() {
    let h = BleServiceHarness()
    let malformedBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    connect(h, remoteId: "not-a-uuid") { malformedBox.values.append($0) }
    assertFailure(
      h.onQueue { malformedBox.values.first },
      code: "connect",
      messageEquals: "invalid remoteId",
      details: "not-a-uuid"
    )
    XCTAssertTrue(h.onQueue { h.radio.connectCalls }.isEmpty)
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)

    let negativeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    connect(h, timeoutMs: -1) { negativeBox.values.append($0) }
    assertFailure(
      h.onQueue { negativeBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )
    XCTAssertTrue(h.onQueue { h.radio.connectCalls }.isEmpty)

    let off = BleServiceHarness(initialState: .off)
    let offBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    connect(off) { offBox.values.append($0) }
    assertFailure(
      off.onQueue { offBox.values.first },
      code: "connect",
      messageContains: "bluetooth must be turned on",
      details: deviceId
    )
    XCTAssertTrue(off.onQueue { off.radio.connectCalls }.isEmpty)

    let unknown = BleServiceHarness()
    unknown.radio.connectHandler = { _ in false }
    let compact = deviceId.lowercased().replacingOccurrences(of: "-", with: "")
    let unknownBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    connect(unknown, remoteId: compact) { unknownBox.values.append($0) }
    assertFailure(
      unknown.onQueue { unknownBox.values.first },
      code: "connect",
      messageEquals: "Peripheral not found",
      details: deviceId
    )
    XCTAssertEqual(unknown.onQueue { unknown.radio.connectCalls }, [deviceId])
    XCTAssertTrue(unknown.snapshot().sessionPhases.isEmpty)
    unknown.onQueue { unknown.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertTrue(
      unknown.eventsSnapshot().isEmpty,
      "a failed lookup retires the identifier"
    )
  }

  func testConnectIsIdempotentWhileConnectingAndConnected() {
    let h = BleServiceHarness()
    let compact = deviceId.lowercased().replacingOccurrences(of: "-", with: "")
    let first = h.request { completion in
      h.service.connect(remoteId: compact, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(first)
    XCTAssertEqual(h.radio.connectCalls, [deviceId])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)

    let second = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(second)
    XCTAssertEqual(
      h.radio.connectCalls,
      [deviceId],
      "an in-flight connect is not restarted"
    )

    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.radio.connectCalls, [deviceId])

    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertEqual(
      h.eventsSnapshot().count,
      1,
      "a duplicate didConnect is ignored"
    )

    let third = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(third)
    XCTAssertEqual(h.radio.connectCalls, [deviceId])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
  }

  func testConnectTimeoutCancelsAndWaitsForTheDisconnectCallback() {
    let h = BleServiceHarness()
    let accepted = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 40, completion: completion)
    }
    assertSuccessBool(accepted)
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [40])

    h.fireTimeouts()

    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    h.onQueue {
      h.service.radioDidDisconnect(
        remoteId: deviceId,
        code: 6,
        description: "timed out"
      )
    }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 6, description: "timed out")]
    )
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
  }

  func testDidConnectCancelsTheConnectTimeout() {
    let h = BleServiceHarness()
    let accepted = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 40, completion: completion)
    }
    assertSuccessBool(accepted)
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [40])
    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.pendingTimeoutCancelled(), [true])

    h.fireTimeouts()

    XCTAssertTrue(h.onQueue { h.radio.cancelConnectionCalls }.isEmpty)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
    XCTAssertEqual(h.eventsSnapshot().count, 1)
  }

  func testDisconnectTransitionsToCancellingAndPublishesOnRadioCallback() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    h.resetEvents()

    let outcome = h.request { completion in
      h.service.disconnect(remoteId: deviceId.lowercased(), completion: completion)
    }
    assertSuccessBool(outcome)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    XCTAssertTrue(
      h.snapshot().notifyingRefs.isEmpty,
      "pending notify state is cleared before the radio callback"
    )
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
    XCTAssertTrue(h.eventsSnapshot().isEmpty)

    h.onQueue {
      h.service.radioDidDisconnect(
        remoteId: deviceId,
        code: 4,
        description: "peer closed"
      )
    }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 4, description: "peer closed")]
    )
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
  }

  func testDisconnectIsIdempotentAndValidatesIdentifier() {
    let h = BleServiceHarness()
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: otherId, completion: completion)
      }
    )
    XCTAssertTrue(h.onQueue { h.radio.cancelConnectionCalls }.isEmpty)

    assertFailure(
      h.request { completion in
        h.service.disconnect(remoteId: "not-a-uuid", completion: completion)
      },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    connectedSession(h)
    h.resetEvents()
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)

    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: nil, description: nil)
    }
    XCTAssertEqual(h.eventsSnapshot(), [.disconnected(remoteId: deviceId)])
  }

  func testLateDidConnectWhileCancellingCancelsAgainAndConverges() {
    let h = BleServiceHarness()
    connectedSession(h)
    h.resetEvents()

    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)

    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }

    XCTAssertEqual(
      h.onQueue { h.radio.cancelConnectionCalls },
      [deviceId, deviceId],
      "the racing connection is cancelled immediately again"
    )
    XCTAssertEqual(h.eventsSnapshot(), [
      .connected(remoteId: deviceId),
      .disconnected(remoteId: deviceId),
    ])
    let snapshot = h.snapshot()
    XCTAssertTrue(snapshot.sessionPhases.isEmpty)
    XCTAssertEqual(snapshot.pendingOperationCount, 0)

    let eventCount = h.eventsSnapshot().count
    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: nil, description: nil)
      h.service.radioDidConnect(remoteId: deviceId)
    }
    XCTAssertEqual(
      h.eventsSnapshot().count,
      eventCount,
      "the retired peer cannot be restored or disconnected twice"
    )
  }

  func testConnectWhileCancellingReplacesTheDyingSession() {
    let h = BleServiceHarness()
    connectedSession(h)
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)

    let reconnect = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(reconnect)
    XCTAssertEqual(h.radio.connectCalls, [deviceId, deviceId])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)

    h.resetEvents()
    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
  }

  private func replaceCancellingSession(
    _ h: BleServiceHarness
  ) -> (old: Int, new: Int)? {
    connectedSession(h)
    guard let oldGeneration = h.snapshot().sessionGenerations[deviceId] else {
      XCTFail("expected a generation for the live session")
      return nil
    }
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    let reconnect = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(reconnect)
    guard let newGeneration = h.snapshot().sessionGenerations[deviceId] else {
      XCTFail("expected a generation for the replacement session")
      return nil
    }
    XCTAssertNotEqual(newGeneration, oldGeneration)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    h.resetEvents()
    return (oldGeneration, newGeneration)
  }

  func testLateDisconnectFromCancelledAttemptDoesNotTearDownReplacementSession() {
    let h = BleServiceHarness()
    guard let generations = replaceCancellingSession(h) else { return }

    h.onQueue {
      h.service.radioDidDisconnect(
        remoteId: deviceId,
        attempt: generations.old,
        code: 7,
        description: "cancelled attempt"
      )
    }
    XCTAssertEqual(
      h.snapshot().sessionPhases[deviceId],
      .connecting,
      "a late disconnect for the superseded attempt must be ignored"
    )
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)

    h.onQueue {
      h.service.radioDidConnect(
        remoteId: deviceId,
        attempt: generations.new
      )
    }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)

    // Even after the replacement connected, a late terminal callback for the
    // superseded attempt must not tear it down.
    h.resetEvents()
    h.onQueue {
      h.service.radioDidDisconnect(
        remoteId: deviceId,
        attempt: generations.old,
        code: 9,
        description: "late cancelled attempt"
      )
    }
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
  }

  func testLateFailToConnectFromCancelledAttemptDoesNotTearDownReplacementSession() {
    let h = BleServiceHarness()
    assertSuccessBool(
      h.request { completion in
        h.service.connect(remoteId: deviceId, timeoutMs: 40, completion: completion)
      }
    )
    h.fireTimeouts()
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    guard let oldGeneration = h.snapshot().sessionGenerations[deviceId] else {
      return XCTFail("expected a generation for the cancelled session")
    }
    let reconnect = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(reconnect)
    guard let newGeneration = h.snapshot().sessionGenerations[deviceId] else {
      return XCTFail("expected a generation for the replacement session")
    }
    XCTAssertNotEqual(newGeneration, oldGeneration)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    h.resetEvents()

    h.onQueue {
      h.service.radioDidFailToConnect(
        remoteId: deviceId,
        attempt: oldGeneration,
        code: 7,
        description: "cancelled attempt"
      )
    }
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)

    // The replacement attempt's own failure still cleans up normally.
    h.onQueue {
      h.service.radioDidFailToConnect(
        remoteId: deviceId,
        attempt: newGeneration,
        code: 8,
        description: "new attempt failed"
      )
    }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 8, description: "new attempt failed")]
    )
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
  }

  func testLateConnectFromCancelledAttemptIsIgnoredForReplacementSession() {
    let h = BleServiceHarness()
    guard let generations = replaceCancellingSession(h) else { return }

    h.onQueue {
      h.service.radioDidConnect(
        remoteId: deviceId,
        attempt: generations.old
      )
    }
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)

    h.onQueue {
      h.service.radioDidConnect(
        remoteId: deviceId,
        attempt: generations.new
      )
    }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
  }

  func testTokenizedConnectWithoutASessionDoesNotRestoreAConnection() {
    let h = BleServiceHarness()
    h.onQueue { h.service.radioDidConnect(remoteId: deviceId, attempt: 99) }
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
  }

  func testDidFailToConnectCleansUpAndPublishesDisconnected() {
    let h = BleServiceHarness()
    assertSuccessBool(
      h.request { completion in
        h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
      }
    )
    h.onQueue {
      h.service.radioDidFailToConnect(
        remoteId: deviceId.lowercased(),
        code: 7,
        description: "connect failed"
      )
    }
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 7, description: "connect failed")]
    )
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)

    h.onQueue {
      h.service.radioDidFailToConnect(
        remoteId: deviceId,
        code: 8,
        description: "late"
      )
    }
    XCTAssertEqual(h.eventsSnapshot().count, 1)
  }

  func testDidDisconnectFailsAllPendingRequestsClearsGattAndNotifications() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    let notifyRef = ref(notifyCharUuid)
    XCTAssertTrue(h.snapshot().notifyingRefs.contains(notifyRef))
    h.radio.canSendWithoutResponseHandler = { _ in false }

    let discoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { discoveryBox.values.append($0) }
    let notifyBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: indicateCharUuid, enable: true) {
      notifyBox.values.append($0)
    }
    let writeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false) {
      writeBox.values.append($0)
    }
    let noResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x02]), withoutResponse: true) {
      noResponseBox.values.append($0)
    }
    XCTAssertEqual(h.snapshot().pendingOperationCount, 4)
    h.resetEvents()

    h.onQueue {
      h.service.radioDidDisconnect(
        remoteId: deviceId,
        code: 8,
        description: "link lost"
      )
    }

    XCTAssertEqual(h.onQueue { discoveryBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { notifyBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { writeBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { noResponseBox.values.count }, 1)
    assertFailure(
      discoveryBox.values.first,
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      notifyBox.values.first,
      code: "setNotifyValue",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      writeBox.values.first,
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      noResponseBox.values.first,
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 8, description: "link lost")]
    )
    let snapshot = h.snapshot()
    XCTAssertTrue(snapshot.sessionPhases.isEmpty)
    XCTAssertTrue(snapshot.connectedRemoteIds.isEmpty)
    XCTAssertTrue(snapshot.notifyingRefs.isEmpty)
    XCTAssertEqual(snapshot.pendingOperationCount, 0)

    h.onQueue { h.service.radioDidUpdateValue(notifyRef, value: Data([0xAA])) }
    h.drain()
    XCTAssertTrue(
      h.batchesSnapshot().isEmpty,
      "notifications from the closed session are dropped"
    )

    // Late callbacks for the retired session are ignored.
    h.onQueue {
      h.service.radioDidWriteValue(ref(writeCharUuid), error: nil)
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: standardServices,
        error: nil
      )
      h.service.radioIsReadyToSendWriteWithoutResponse(remoteId: deviceId)
    }
    XCTAssertEqual(h.eventsSnapshot().count, 1)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testRestoredConnectionIsPublishedAndReplayed() {
    let h = BleServiceHarness()
    h.onQueue { h.service.radioDidConnect(remoteId: deviceId.lowercased()) }
    h.onQueue { h.service.radioDidConnect(remoteId: otherId) }

    XCTAssertEqual(h.eventsSnapshot(), [
      .connected(remoteId: deviceId),
      .connected(remoteId: otherId),
    ])
    XCTAssertEqual(h.snapshot().connectedRemoteIds, [otherId, deviceId])

    let replayBeforeScan = h.onQueue { () -> [BleCentralEvent] in
      var captured: [BleCentralEvent] = []
      h.service.subscriptionReplayEvents { captured = $0 }
      return captured
    }
    XCTAssertEqual(replayBeforeScan, [
      .adapterStateChanged(.on),
      .connected(remoteId: otherId),
      .connected(remoteId: deviceId),
    ])

    assertSuccessBool(startScan(h))
    let replay = h.onQueue { () -> [BleCentralEvent] in
      var captured: [BleCentralEvent] = []
      h.service.subscriptionReplayEvents { captured = $0 }
      return captured
    }
    XCTAssertEqual(replay, [
      .adapterStateChanged(.on),
      .connected(remoteId: otherId),
      .connected(remoteId: deviceId),
      .scanStateChanged(isScanning: true, scanId: 1),
    ])

    let box = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { box.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: standardServices,
        error: nil
      )
    }
    if let outcome = h.onQueue({ box.values.first }),
       case let .success(discovered) = outcome {
      XCTAssertEqual(discovered.remoteId, deviceId)
      XCTAssertEqual(discovered.services.count, 1)
    } else {
      XCTFail("a restored connected session must support service discovery")
    }
  }

  func testLateCallbacksFromARetiredSessionAreIgnoredUntilANewConnect() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: nil, description: nil)
    }
    h.resetEvents()

    h.onQueue {
      h.service.radioDidConnect(remoteId: deviceId)
      h.service.radioDidDisconnect(remoteId: deviceId, code: 1, description: "late")
      h.service.radioDidFailToConnect(
        remoteId: deviceId,
        code: 1,
        description: "late"
      )
    }
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)

    let reconnect = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 5_000, completion: completion)
    }
    assertSuccessBool(reconnect)
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connecting)
    h.onQueue { h.service.radioDidConnect(remoteId: deviceId) }
    XCTAssertEqual(h.eventsSnapshot(), [.connected(remoteId: deviceId)])
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .connected)
  }

  // MARK: - Service discovery

  func testDiscoverServicesRequiresConnectedSessionAndValidArguments() {
    let h = BleServiceHarness()
    let noSessionBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { noSessionBox.values.append($0) }
    assertFailure(
      h.onQueue { noSessionBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.discoverServicesCalls }.isEmpty)

    let invalidTimeoutBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h, timeoutMs: -1) { invalidTimeoutBox.values.append($0) }
    assertFailure(
      h.onQueue { invalidTimeoutBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let invalidIdBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h, remoteId: "not-a-uuid") { invalidIdBox.values.append($0) }
    assertFailure(
      h.onQueue { invalidIdBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let connecting = BleServiceHarness()
    assertSuccessBool(
      connecting.request { completion in
        connecting.service.connect(
          remoteId: deviceId,
          timeoutMs: 5_000,
          completion: completion
        )
      }
    )
    let connectingBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(connecting) { connectingBox.values.append($0) }
    assertFailure(
      connecting.onQueue { connectingBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )

    let off = BleServiceHarness(initialState: .off)
    let offBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(off) { offBox.values.append($0) }
    assertFailure(
      off.onQueue { offBox.values.first },
      code: "discoverServices",
      messageContains: "bluetooth must be turned on"
    )
    XCTAssertTrue(off.onQueue { off.radio.discoverServicesCalls }.isEmpty)
  }

  func testDiscoverServicesWaitsForRadioAndReturnsPrimaryTreeWithMtu() {
    let h = BleServiceHarness()
    connectedSession(h)
    h.radio.maximumWriteLengthHandler = { _, withoutResponse in
      withoutResponse ? 185 : 182
    }
    let tree = standardServices
    let box = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { box.values.append($0) }

    XCTAssertTrue(
      h.onQueue { box.values.isEmpty },
      "must wait for the characteristic callbacks"
    )
    XCTAssertEqual(h.onQueue { h.radio.discoverServicesCalls }, [deviceId])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)

    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: tree,
        error: nil
      )
    }

    let outcomes = h.onQueue { box.values }
    XCTAssertEqual(outcomes.count, 1)
    let expectedPrimary = tree.filter { $0.primary }
    let expected = BleDiscoveredServices(
      remoteId: deviceId,
      mtu: 185,
      services: expectedPrimary
    )
    if let outcome = outcomes.first, case let .success(discovered) = outcome {
      XCTAssertEqual(discovered, expected)
      XCTAssertEqual(
        discovered.dictionary as NSDictionary,
        expected.dictionary as NSDictionary
      )
    } else {
      XCTFail("expected a completed service tree")
    }
    XCTAssertEqual(h.onQueue { h.radio.maximumWriteLengthCalls }, [
      BleTestRadio.MaxWriteLengthCall(remoteId: deviceId, withoutResponse: true)
    ])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testDiscoverServicesFallsBackToWithResponseMtuAndClampsNegative() {
    let h = BleServiceHarness()
    connectedSession(h)
    h.radio.maximumWriteLengthHandler = { _, withoutResponse in
      withoutResponse ? 0 : 512
    }
    let box = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { box.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: [],
        error: nil
      )
    }
    if let outcome = h.onQueue({ box.values.first }),
       case let .success(discovered) = outcome {
      XCTAssertEqual(discovered.mtu, 512)
      XCTAssertTrue(discovered.services.isEmpty)
    } else {
      XCTFail("expected fallback MTU success")
    }
    XCTAssertEqual(Array(h.onQueue { h.radio.maximumWriteLengthCalls }.suffix(2)), [
      BleTestRadio.MaxWriteLengthCall(remoteId: deviceId, withoutResponse: true),
      BleTestRadio.MaxWriteLengthCall(remoteId: deviceId, withoutResponse: false),
    ])

    let clamped = BleServiceHarness()
    connectedSession(clamped)
    clamped.radio.maximumWriteLengthHandler = { _, _ in -5 }
    let clampedBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(clamped) { clampedBox.values.append($0) }
    clamped.onQueue {
      clamped.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: [],
        error: nil
      )
    }
    if let outcome = clamped.onQueue({ clampedBox.values.first }),
       case let .success(discovered) = outcome {
      XCTAssertEqual(discovered.mtu, 0)
    } else {
      XCTFail("expected clamped MTU success")
    }
  }

  func testDiscoverServicesFailureTimeoutAndSupersede() {
    let h = BleServiceHarness()
    connectedSession(h)

    let errorBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { errorBox.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: nil,
        error: BleRadioFailure(code: 10, message: "gatt failed")
      )
    }
    assertFailure(
      h.onQueue { errorBox.values.first },
      code: "discoverServices",
      messageEquals: "gatt failed",
      details: deviceId
    )

    let timeoutBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h, timeoutMs: 40) { timeoutBox.values.append($0) }
    h.fireTimeouts()
    let timeoutOutcomes = h.onQueue { timeoutBox.values }
    XCTAssertEqual(timeoutOutcomes.count, 1)
    assertFailure(
      timeoutOutcomes.first,
      code: "discoverServices",
      messageContains: "timeout",
      details: deviceId
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: standardServices,
        error: nil
      )
    }
    XCTAssertEqual(
      h.onQueue { timeoutBox.values.count },
      1,
      "a late completion after timeout is ignored"
    )

    let firstBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    let secondBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { firstBox.values.append($0) }
    discover(h) { secondBox.values.append($0) }
    assertFailure(
      h.onQueue { firstBox.values.first },
      code: "discoverServices",
      messageContains: "superseded",
      details: deviceId
    )
    XCTAssertEqual(h.onQueue { h.radio.discoverServicesCalls }.count, 4)
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: standardServices,
        error: nil
      )
    }
    if let outcome = h.onQueue({ secondBox.values.first }),
       case let .success(discovered) = outcome {
      XCTAssertEqual(discovered.remoteId, deviceId)
      XCTAssertEqual(discovered.services.count, 1)
    } else {
      XCTFail("the superseding discovery must complete")
    }
  }

  func testDiscoverServicesDisconnectFailsThePendingRequest() {
    let h = BleServiceHarness()
    connectedSession(h)
    h.resetEvents()
    let box = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { box.values.append($0) }
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)

    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: 3, description: "gone")
    }

    assertFailure(
      h.onQueue { box.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
    XCTAssertEqual(
      h.eventsSnapshot(),
      [.disconnected(remoteId: deviceId, code: 3, description: "gone")]
    )
  }

  // MARK: - Notifications (setNotifyValue)

  func testSetNotifyValueValidatesSessionCharacteristicAndProperties() {
    let h = BleServiceHarness()
    let disconnectedBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, enable: true) { disconnectedBox.values.append($0) }
    assertFailure(
      h.onQueue { disconnectedBox.values.first },
      code: "setNotifyValue",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.setNotifyCalls }.isEmpty)

    let off = BleServiceHarness(initialState: .off)
    let offBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(off, enable: true) { offBox.values.append($0) }
    assertFailure(
      off.onQueue { offBox.values.first },
      code: "setNotifyValue",
      messageContains: "bluetooth must be turned on"
    )
    XCTAssertTrue(off.onQueue { off.radio.setNotifyCalls }.isEmpty)

    readySession(h)

    let badCharacteristicBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: "not-a-uuid", enable: true) {
      badCharacteristicBox.values.append($0)
    }
    assertFailure(
      h.onQueue { badCharacteristicBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let badTimeoutBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, enable: true, timeoutMs: -1) { badTimeoutBox.values.append($0) }
    assertFailure(
      h.onQueue { badTimeoutBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let missingBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: unknownCharUuid, enable: true) {
      missingBox.values.append($0)
    }
    assertFailure(
      h.onQueue { missingBox.values.first },
      code: "setNotifyValue",
      messageContains: "characteristic not found",
      details: deviceId
    )

    let readBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: readCharUuid, enable: true) {
      readBox.values.append($0)
    }
    assertFailure(
      h.onQueue { readBox.values.first },
      code: "setNotifyValue",
      messageContains: "does not support notify or indicate",
      details: deviceId
    )

    let writeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: writeCharUuid, enable: true) {
      writeBox.values.append($0)
    }
    assertFailure(
      h.onQueue { writeBox.values.first },
      code: "setNotifyValue",
      messageContains: "does not support notify or indicate",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.setNotifyCalls }.isEmpty)
  }

  func testSetNotifyValueEnableDisableAndIndicateUpdateNotifyingRefs() {
    let h = BleServiceHarness()
    readySession(h)
    let notifyRef = ref(notifyCharUuid)

    let enableBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: "9999", enable: true) {
      enableBox.values.append($0)
    }
    XCTAssertTrue(
      h.onQueue { enableBox.values.isEmpty },
      "the request waits for the radio callback"
    )
    XCTAssertEqual(h.onQueue { h.radio.setNotifyCalls }, [
      BleTestRadio.NotifyCall(ref: notifyRef, enabled: true)
    ])
    XCTAssertTrue(h.snapshot().notifyingRefs.isEmpty)

    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: true,
        error: nil
      )
    }
    let enableOutcome = h.onQueue { enableBox.values.first }
    assertSuccessBool(enableOutcome)
    XCTAssertEqual(h.onQueue { enableBox.values.count }, 1)
    XCTAssertEqual(h.snapshot().notifyingRefs, Set([notifyRef]))

    let disableBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: false) {
      disableBox.values.append($0)
    }
    XCTAssertEqual(h.onQueue { h.radio.setNotifyCalls.last }, BleTestRadio.NotifyCall(
      ref: notifyRef,
      enabled: false
    ))
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: nil
      )
    }
    assertSuccessBool(h.onQueue { disableBox.values.first })
    XCTAssertTrue(h.snapshot().notifyingRefs.isEmpty)

    let indicateRef = ref(indicateCharUuid)
    let indicateBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: indicateCharUuid, enable: true) {
      indicateBox.values.append($0)
    }
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        indicateRef,
        isNotifying: true,
        error: nil
      )
    }
    assertSuccessBool(h.onQueue { indicateBox.values.first })
    XCTAssertEqual(h.snapshot().notifyingRefs, Set([indicateRef]))
  }

  func testSetNotifyValuePropagatesErrorsTimeoutsAndSupersedes() {
    let h = BleServiceHarness()
    readySession(h)
    let notifyRef = ref(notifyCharUuid)

    let errorBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: true) {
      errorBox.values.append($0)
    }
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: BleRadioFailure(code: 3, message: "notify denied")
      )
    }
    assertFailure(
      h.onQueue { errorBox.values.first },
      code: "setNotifyValue",
      messageEquals: "notify denied",
      details: deviceId
    )
    XCTAssertFalse(h.snapshot().notifyingRefs.contains(notifyRef))

    let timeoutBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: true, timeoutMs: 40) {
      timeoutBox.values.append($0)
    }
    h.fireTimeouts()
    let timeoutOutcomes = h.onQueue { timeoutBox.values }
    XCTAssertEqual(timeoutOutcomes.count, 1)
    assertFailure(
      timeoutOutcomes.first,
      code: "setNotifyValue",
      messageContains: "timeout",
      details: deviceId
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: true,
        error: nil
      )
    }
    // CoreBluetooth's clean `isNotifying` state is mirrored even when no
    // pending request remains so `notifyingRefs` never desynchronizes from the
    // peripheral; the timed-out caller still received only its timeout failure.
    XCTAssertEqual(h.onQueue { timeoutBox.values.count }, 1)
    XCTAssertEqual(
      h.snapshot().notifyingRefs,
      Set([notifyRef]),
      "a clean late callback mirrors the peripheral's live isNotifying state"
    )
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: nil
      )
    }
    XCTAssertTrue(
      h.snapshot().notifyingRefs.isEmpty,
      "an unsolicited isNotifying=false callback clears notifyingRefs"
    )

    let firstBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    let secondBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: true) {
      firstBox.values.append($0)
    }
    setNotify(h, characteristicUuid: notifyCharUuid, enable: false) {
      secondBox.values.append($0)
    }
    assertFailure(
      h.onQueue { firstBox.values.first },
      code: "setNotifyValue",
      messageContains: "superseded",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { secondBox.values.isEmpty })
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: nil
      )
    }
    assertSuccessBool(h.onQueue { secondBox.values.first })
    XCTAssertTrue(h.snapshot().notifyingRefs.isEmpty)
  }

  // MARK: - Notification data plane

  func testNotificationsOnlyForwardForEnabledCharacteristicsWithNonEmptyValues() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    assertSuccessBool(enableNotifications(h, characteristicUuid: indicateCharUuid))
    h.resetBatches()

    let notifyRef = ref(notifyCharUuid)
    let indicateRef = ref(indicateCharUuid)
    let readRef = ref(readCharUuid)
    let writeRef = ref(writeCharUuid)
    let first = Data([0x01, 0x02])
    let second = Data([0x03, 0x04, 0x05])

    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: first)
      h.service.radioDidUpdateValue(readRef, value: Data([0x09]))
      h.service.radioDidUpdateValue(notifyRef, value: nil)
      h.service.radioDidUpdateValue(notifyRef, value: Data())
      h.service.radioDidUpdateValue(indicateRef, value: second)
      h.service.radioDidUpdateValue(writeRef, value: Data([0x0A]))
    }
    h.drain()

    XCTAssertEqual(h.batchesSnapshot(), [[
      BleNotification(ref: notifyRef, value: first),
      BleNotification(ref: indicateRef, value: second),
    ]])

    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x06]))
    }
    h.drain()
    XCTAssertEqual(h.batchesSnapshot().count, 2)
    XCTAssertEqual(
      h.batchesSnapshot().last,
      [BleNotification(ref: notifyRef, value: Data([0x06]))]
    )

    assertSuccessBool(disableNotifications(h, characteristicUuid: notifyCharUuid))
    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x07]))
    }
    h.drain()
    XCTAssertEqual(
      h.batchesSnapshot().count,
      2,
      "a disabled characteristic no longer forwards"
    )
    XCTAssertEqual(h.snapshot().notifyingRefs, Set([indicateRef]))
  }

  func testNotificationsAreDroppedWithoutAHandlerAndKeepArrivalOrder() {
    let h = BleServiceHarness(captureNotifications: false)
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    let notifyRef = ref(notifyCharUuid)

    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x01]))
    }
    h.drain()

    var received: [[BleNotification]] = []
    h.onQueue {
      h.service.onNotifications = { batch in
        received.append(batch)
      }
    }
    h.drain()
    XCTAssertTrue(
      received.isEmpty,
      "notifications without a handler are dropped, not replayed"
    )

    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x02]))
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x03]))
    }
    h.drain()
    XCTAssertEqual(received, [[
      BleNotification(ref: notifyRef, value: Data([0x02])),
      BleNotification(ref: notifyRef, value: Data([0x03])),
    ]])
  }

  func testNotificationEpochProviderDropsDetachedAndStaleEpochNotifications() {
    var epoch: Int?
    let h = BleServiceHarness(notificationEpochProvider: { epoch })
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    let notifyRef = ref(notifyCharUuid)

    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x01]))
    }
    h.drain()
    XCTAssertTrue(
      h.batchesSnapshot().isEmpty,
      "a notification arriving while no listener is attached is dropped"
    )

    h.onQueue {
      epoch = 1
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x02]))
      epoch = 2
    }
    h.drain()
    XCTAssertTrue(
      h.batchesSnapshot().isEmpty,
      "a listener epoch change before flush drops the stale batch"
    )

    h.onQueue {
      epoch = 2
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x03]))
    }
    h.drain()
    XCTAssertEqual(h.batchesSnapshot(), [[
      BleNotification(ref: notifyRef, value: Data([0x03])),
    ]])
  }

  // MARK: - Writes

  func testWriteCharacteristicValidatesArgumentsAdapterCharacteristicAndProperties() {
    let h = BleServiceHarness()
    let disconnectedBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false) {
      disconnectedBox.values.append($0)
    }
    assertFailure(
      h.onQueue { disconnectedBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )

    let off = BleServiceHarness(initialState: .off)
    let offBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(off, value: Data([0x01]), withoutResponse: false) {
      offBox.values.append($0)
    }
    assertFailure(
      off.onQueue { offBox.values.first },
      code: "writeCharacteristic",
      messageContains: "bluetooth must be turned on"
    )
    XCTAssertTrue(off.onQueue { off.radio.writeCalls }.isEmpty)

    readySession(h)

    let badCharacteristicBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, characteristicUuid: "not-a-uuid", value: Data([0x01]), withoutResponse: false) {
      badCharacteristicBox.values.append($0)
    }
    assertFailure(
      h.onQueue { badCharacteristicBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let badTimeoutBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false, timeoutMs: -1) {
      badTimeoutBox.values.append($0)
    }
    assertFailure(
      h.onQueue { badTimeoutBox.values.first },
      code: "bad_args",
      messageEquals: "invalid arguments"
    )

    let missingBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      characteristicUuid: unknownCharUuid,
      value: Data([0x01]),
      withoutResponse: false
    ) {
      missingBox.values.append($0)
    }
    assertFailure(
      h.onQueue { missingBox.values.first },
      code: "writeCharacteristic",
      messageContains: "characteristic not found",
      details: deviceId
    )

    let noWriteWithoutResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      characteristicUuid: notifyCharUuid,
      value: Data([0x01]),
      withoutResponse: true
    ) {
      noWriteWithoutResponseBox.values.append($0)
    }
    assertFailure(
      h.onQueue { noWriteWithoutResponseBox.values.first },
      code: "writeCharacteristic",
      messageContains: "does not support write without response",
      details: deviceId
    )

    let noWriteBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      characteristicUuid: notifyCharUuid,
      value: Data([0x01]),
      withoutResponse: false
    ) {
      noWriteBox.values.append($0)
    }
    assertFailure(
      h.onQueue { noWriteBox.values.first },
      code: "writeCharacteristic",
      messageContains: "does not support write",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
  }

  func testWriteCharacteristicRejectsPayloadsLongerThanMaximumWriteLength() {
    let h = BleServiceHarness()
    readySession(h)
    h.radio.maximumWriteLengthHandler = { _, withoutResponse in
      withoutResponse ? 20 : 18
    }
    let writeRef = ref(writeCharUuid)

    let tooLongWithResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      value: Data(repeating: 0x01, count: 19),
      withoutResponse: false
    ) {
      tooLongWithResponseBox.values.append($0)
    }
    assertFailure(
      h.onQueue { tooLongWithResponseBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "write payload too large: 19 bytes exceeds 18 bytes (withResponse)",
      details: deviceId
    )

    let tooLongWithoutResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      value: Data(repeating: 0x02, count: 21),
      withoutResponse: true
    ) {
      tooLongWithoutResponseBox.values.append($0)
    }
    assertFailure(
      h.onQueue { tooLongWithoutResponseBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "write payload too large: 21 bytes exceeds 20 bytes (withoutResponse)",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)

    let exactWithResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      value: Data(repeating: 0x03, count: 18),
      withoutResponse: false
    ) {
      exactWithResponseBox.values.append($0)
    }
    XCTAssertTrue(h.onQueue { exactWithResponseBox.values.isEmpty })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data(repeating: 0x03, count: 18),
        withoutResponse: false
      )
    ])
    h.onQueue { h.service.radioDidWriteValue(writeRef, error: nil) }
    assertSuccessBool(h.onQueue { exactWithResponseBox.values.first })

    h.radio.canSendWithoutResponseHandler = { _ in true }
    let exactWithoutResponseBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(
      h,
      value: Data(repeating: 0x04, count: 20),
      withoutResponse: true
    ) {
      exactWithoutResponseBox.values.append($0)
    }
    assertSuccessBool(h.onQueue { exactWithoutResponseBox.values.first })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }.count, 2)
    XCTAssertEqual(h.onQueue { h.radio.writeCalls.last?.value.count }, 20)
    XCTAssertEqual(h.onQueue { h.radio.writeCalls.last?.withoutResponse }, true)
  }

  func testWithResponseWriteWaitsForRadioCallbackAndPropagatesErrorsAndTimeout() {
    let h = BleServiceHarness()
    readySession(h)
    let writeRef = ref(writeCharUuid)
    let otherRef = ref(writeCharUuid, remoteId: otherId)

    let firstBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x09, 0x08]), withoutResponse: false) {
      firstBox.values.append($0)
    }
    XCTAssertTrue(h.onQueue { firstBox.values.isEmpty })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data([0x09, 0x08]),
        withoutResponse: false
      )
    ])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)

    h.onQueue { h.service.radioDidWriteValue(otherRef, error: nil) }
    XCTAssertTrue(
      h.onQueue { firstBox.values.isEmpty },
      "a callback for another peer is ignored"
    )
    h.onQueue { h.service.radioDidWriteValue(writeRef, error: nil) }
    assertSuccessBool(h.onQueue { firstBox.values.first })
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)

    let errorBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x07]), withoutResponse: false) {
      errorBox.values.append($0)
    }
    h.onQueue {
      h.service.radioDidWriteValue(
        writeRef,
        error: BleRadioFailure(code: 5, message: "write rejected")
      )
    }
    assertFailure(
      h.onQueue { errorBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "write rejected",
      details: deviceId
    )

    let timeoutBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x06]), withoutResponse: false, timeoutMs: 40) {
      timeoutBox.values.append($0)
    }
    h.fireTimeouts()
    let timeoutOutcomes = h.onQueue { timeoutBox.values }
    XCTAssertEqual(timeoutOutcomes.count, 1)
    assertFailure(
      timeoutOutcomes.first,
      code: "writeCharacteristic",
      messageContains: "timeout",
      details: deviceId
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
    h.onQueue { h.service.radioDidWriteValue(writeRef, error: nil) }
    XCTAssertEqual(h.onQueue { timeoutBox.values.count }, 1)
  }

  func testWithoutResponseWriteWithCreditWritesImmediately() {
    let h = BleServiceHarness()
    readySession(h)
    let writeRef = ref(writeCharUuid)
    h.radio.canSendWithoutResponseHandler = { _ in true }

    let box = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01, 0x02, 0x03]), withoutResponse: true) {
      box.values.append($0)
    }

    assertSuccessBool(h.onQueue { box.values.first })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data([0x01, 0x02, 0x03]),
        withoutResponse: true
      )
    ])
    XCTAssertEqual(h.onQueue { h.radio.canSendCalls }, [deviceId])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testWithoutResponseWriteWaitsForReadyWhenNoCreditAndRespectsTheReadyGate() {
    let h = BleServiceHarness()
    readySession(h)
    let writeRef = ref(writeCharUuid)
    var credit = 0
    h.radio.canSendWithoutResponseHandler = { _ in credit > 0 }
    h.radio.writeHandler = { _ in credit -= 1 }

    let firstBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    let secondBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: true) {
      firstBox.values.append($0)
    }
    write(h, value: Data([0x02]), withoutResponse: true) {
      secondBox.values.append($0)
    }
    XCTAssertTrue(
      h.onQueue { firstBox.values.isEmpty && secondBox.values.isEmpty }
    )
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 2)

    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(remoteId: otherId)
    }
    XCTAssertTrue(
      h.onQueue { h.radio.writeCalls }.isEmpty,
      "ready for another peer is ignored"
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 2)

    // A spurious ready callback without transmit credit writes nothing.
    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(
        remoteId: deviceId.lowercased()
      )
    }
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 2)

    // One transmit credit flushes exactly one queued write; the second stays
    // queued for the next ready callback instead of overrunning the gate.
    credit = 1
    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(
        remoteId: deviceId.lowercased()
      )
    }
    assertSuccessBool(h.onQueue { firstBox.values.first })
    XCTAssertTrue(h.onQueue { secondBox.values.isEmpty })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data([0x01]),
        withoutResponse: true
      )
    ])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)

    // The next ready callback grants another credit and flushes the rest in
    // order.
    credit = 1
    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(
        remoteId: deviceId.lowercased()
      )
    }
    assertSuccessBool(h.onQueue { secondBox.values.first })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data([0x01]),
        withoutResponse: true
      ),
      BleTestRadio.WriteCall(
        ref: writeRef,
        value: Data([0x02]),
        withoutResponse: true
      ),
    ])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testLinkLossRadioFailuresUseTheExactDisconnectContractMessage() {
    let h = BleServiceHarness()
    readySession(h)
    let writeRef = ref(writeCharUuid)
    let notifyRef = ref(notifyCharUuid)
    let localized = "The specified device has disconnected from us."

    let discoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { discoveryBox.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: nil,
        error: BleRadioFailure(code: 7, message: localized)
      )
    }
    assertFailure(
      h.onQueue { discoveryBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )

    let timeoutDiscoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { timeoutDiscoveryBox.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: nil,
        error: BleRadioFailure(code: 6, message: "Connection timed out.")
      )
    }
    assertFailure(
      h.onQueue { timeoutDiscoveryBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )

    // A non-CoreBluetooth domain code that merely equals 7 is not a link loss.
    let attDiscoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { attDiscoveryBox.values.append($0) }
    h.onQueue {
      h.service.radioDidDiscoverServices(
        remoteId: deviceId,
        services: nil,
        error: BleRadioFailure(
          code: 7,
          message: "Invalid offset",
          domain: "CBATTErrorDomain"
        )
      )
    }
    assertFailure(
      h.onQueue { attDiscoveryBox.values.first },
      code: "discoverServices",
      messageEquals: "Invalid offset",
      details: deviceId
    )

    let notifyBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h) { notifyBox.values.append($0) }
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: BleRadioFailure(code: 7, message: localized)
      )
    }
    assertFailure(
      h.onQueue { notifyBox.values.first },
      code: "setNotifyValue",
      messageEquals: "device is disconnected",
      details: deviceId
    )

    let writeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false) {
      writeBox.values.append($0)
    }
    h.onQueue {
      h.service.radioDidWriteValue(
        writeRef,
        error: BleRadioFailure(code: 7, message: localized)
      )
    }
    assertFailure(
      h.onQueue { writeBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testWithoutResponseWriteFailsOnTimeoutAndDisconnectWithoutWriting() {
    let h = BleServiceHarness()
    readySession(h)
    h.radio.canSendWithoutResponseHandler = { _ in false }

    let timeoutBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: true, timeoutMs: 40) {
      timeoutBox.values.append($0)
    }
    h.fireTimeouts()
    let timeoutOutcomes = h.onQueue { timeoutBox.values }
    XCTAssertEqual(timeoutOutcomes.count, 1)
    assertFailure(
      timeoutOutcomes.first,
      code: "writeCharacteristic",
      messageContains: "timeout",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(remoteId: deviceId)
    }
    XCTAssertTrue(
      h.onQueue { h.radio.writeCalls }.isEmpty,
      "ready after timeout must not flush the dropped write"
    )
    XCTAssertEqual(h.onQueue { timeoutBox.values.count }, 1)

    let disconnectBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x02]), withoutResponse: true) {
      disconnectBox.values.append($0)
    }
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)
    h.onQueue {
      h.service.radioDidDisconnect(remoteId: deviceId, code: 9, description: "gone")
    }
    assertFailure(
      h.onQueue { disconnectBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
  }

  // MARK: - Shutdown

  func testShutdownStopsScanDisconnectsSessionsFailsPendingAndIsIdempotent() {
    let h = BleServiceHarness()
    readySession(h)
    assertSuccessBool(enableNotifications(h, characteristicUuid: notifyCharUuid))
    assertSuccessBool(startScan(h))

    let discoveryBox = BleCompletionBox<Result<BleDiscoveredServices, BleCentralError>>()
    discover(h) { discoveryBox.values.append($0) }
    let writeBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    write(h, value: Data([0x01]), withoutResponse: false) {
      writeBox.values.append($0)
    }
    XCTAssertEqual(h.snapshot().pendingOperationCount, 2)
    h.resetEvents()

    h.onQueue { h.service.shutdown() }

    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
    XCTAssertEqual(h.onQueue { discoveryBox.values.count }, 1)
    XCTAssertEqual(h.onQueue { writeBox.values.count }, 1)
    assertFailure(
      h.onQueue { discoveryBox.values.first },
      code: "discoverServices",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    assertFailure(
      h.onQueue { writeBox.values.first },
      code: "writeCharacteristic",
      messageEquals: "device is disconnected",
      details: deviceId
    )
    XCTAssertEqual(h.eventsSnapshot(), [
      .scanStateChanged(isScanning: false, scanId: 1),
      .disconnected(remoteId: deviceId),
    ])
    let snapshot = h.snapshot()
    XCTAssertTrue(snapshot.isShutdown)
    XCTAssertFalse(snapshot.isScanning)
    XCTAssertEqual(snapshot.scanId, 1)
    XCTAssertTrue(snapshot.sessionPhases.isEmpty)
    XCTAssertTrue(snapshot.connectedRemoteIds.isEmpty)
    XCTAssertTrue(snapshot.notifyingRefs.isEmpty)
    XCTAssertEqual(snapshot.pendingOperationCount, 0)
    XCTAssertTrue(h.onQueue { h.radio.eventSink == nil })

    h.resetEvents()
    h.onQueue { h.service.shutdown() }
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertEqual(h.onQueue { h.radio.cancelConnectionCalls }, [deviceId])
  }

  func testRequestsAfterShutdownFailClosed() {
    let h = BleServiceHarness()
    h.onQueue { h.service.shutdown() }

    let startScanOutcome = h.request { completion in
      h.service.startScan(
        timeoutMs: nil,
        allowDuplicates: true,
        completion: completion
      )
    }
    assertFailure(
      startScanOutcome,
      code: "startScan",
      messageEquals: "device is disconnected"
    )

    let systemOutcome = h.request { completion in
      h.service.getSystemDevices(
        withServices: [serviceUuid],
        completion: completion
      )
    }
    assertFailure(
      systemOutcome,
      code: "getSystemDevices",
      messageEquals: "device is disconnected"
    )

    let connectOutcome = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 1_000, completion: completion)
    }
    assertFailure(
      connectOutcome,
      code: "connect",
      messageEquals: "device is disconnected"
    )

    let discoverOutcome = h.request { completion in
      h.service.discoverServices(
        remoteId: deviceId,
        timeoutMs: 1_000,
        completion: completion
      )
    }
    assertFailure(
      discoverOutcome,
      code: "discoverServices",
      messageEquals: "device is disconnected"
    )

    let notifyOutcome = h.request { completion in
      h.service.setNotifyValue(
        remoteId: deviceId,
        serviceUuid: serviceUuid,
        characteristicUuid: notifyCharUuid,
        enable: true,
        timeoutMs: 1_000,
        completion: completion
      )
    }
    assertFailure(
      notifyOutcome,
      code: "setNotifyValue",
      messageEquals: "device is disconnected"
    )

    let writeOutcome = h.request { completion in
      h.service.writeCharacteristic(
        remoteId: deviceId,
        serviceUuid: serviceUuid,
        characteristicUuid: writeCharUuid,
        value: Data([0x01]),
        withoutResponse: false,
        timeoutMs: 1_000,
        completion: completion
      )
    }
    assertFailure(
      writeOutcome,
      code: "writeCharacteristic",
      messageEquals: "device is disconnected"
    )

    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    assertSuccessBool(stopScan(h))
    let state = h.onQueue { () -> BleAdapterState? in
      var captured: BleAdapterState?
      h.service.getAdapterState { captured = $0 }
      return captured
    }
    XCTAssertEqual(state, .on)
    XCTAssertTrue(h.snapshot().isShutdown)
  }

  func testRadioCallbacksAfterShutdownAreIgnored() {
    let h = BleServiceHarness()
    h.onQueue { h.service.shutdown() }
    h.resetEvents()

    let notifyRef = ref(notifyCharUuid)
    h.onQueue {
      h.service.radioDidUpdateState(.off)
      h.service.radioDidDiscover(advertisement())
      h.service.radioDidConnect(remoteId: deviceId)
      h.service.radioDidDisconnect(remoteId: deviceId, code: 1, description: "late")
      h.service.radioDidFailToConnect(
        remoteId: deviceId,
        code: 1,
        description: "late"
      )
      h.service.radioDidUpdateValue(notifyRef, value: Data([0x01]))
      h.service.radioIsReadyToSendWriteWithoutResponse(remoteId: deviceId)
    }
    h.drain()

    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertTrue(h.batchesSnapshot().isEmpty)
    XCTAssertEqual(h.snapshot().adapterState, .on)
    XCTAssertTrue(h.snapshot().isShutdown)
  }

  func testCancelSettleTimeoutRecoversWhenRadioNeverEmitsDisconnect() {
    let h = BleServiceHarness()
    let accepted = h.request { completion in
      h.service.connect(remoteId: deviceId, timeoutMs: 40, completion: completion)
    }
    assertSuccessBool(accepted)
    // First fireTimeouts() triggers connect timeout -> .cancelling + schedules
    // the bounded cancel-settle timer.
    h.fireTimeouts()
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    XCTAssertTrue(h.eventsSnapshot().isEmpty)
    XCTAssertEqual(
      h.pendingTimeoutMilliseconds(),
      [BleCentralService.cancelSettleTimeoutMs]
    )

    // Second fireTimeouts() simulates CoreBluetooth omitting didDisconnect.
    h.fireTimeouts()
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
    XCTAssertEqual(h.eventsSnapshot(), [.disconnected(remoteId: deviceId)])

    // Explicit disconnect() also settles cleanly if radio never calls back.
    h.resetEvents()
    connectedSession(h)
    h.resetEvents()
    assertSuccessBool(
      h.request { completion in
        h.service.disconnect(remoteId: deviceId, completion: completion)
      }
    )
    XCTAssertEqual(h.snapshot().sessionPhases[deviceId], .cancelling)
    h.fireTimeouts()
    XCTAssertTrue(h.snapshot().sessionPhases.isEmpty)
    XCTAssertEqual(h.eventsSnapshot(), [.disconnected(remoteId: deviceId)])
  }

  func testSupersededSetNotifyIgnoresStaleOppositeCallbackAndSyncsNotifyingRefs() {
    let h = BleServiceHarness()
    readySession(h)
    let notifyRef = ref(notifyCharUuid)

    let disableBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    let enableBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: false) {
      disableBox.values.append($0)
    }
    setNotify(h, characteristicUuid: notifyCharUuid, enable: true) {
      enableBox.values.append($0)
    }
    assertFailure(
      h.onQueue { disableBox.values.first },
      code: "setNotifyValue",
      messageContains: "superseded",
      details: deviceId
    )
    XCTAssertTrue(h.onQueue { enableBox.values.isEmpty })

    // Stale callback for the superseded disable arrives first: must NOT
    // resolve the pending enable=true request as success.
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: nil
      )
    }
    XCTAssertTrue(
      h.onQueue { enableBox.values.isEmpty },
      "stale isNotifying=false must not resolve pending enable=true"
    )
    XCTAssertTrue(h.snapshot().notifyingRefs.isEmpty)

    // Real callback for enable=true arrives: resolves success, updates
    // notifyingRefs, and subsequent notifications are forwarded.
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: true,
        error: nil
      )
    }
    assertSuccessBool(h.onQueue { enableBox.values.first })
    XCTAssertEqual(h.snapshot().notifyingRefs, Set([notifyRef]))

    let payload = Data([0xAA, 0xBB])
    h.onQueue {
      h.service.radioDidUpdateValue(notifyRef, value: payload)
    }
    h.drain()
    XCTAssertEqual(
      h.batchesSnapshot(),
      [[BleNotification(ref: notifyRef, value: payload)]]
    )
  }

  func testNonSupersededSetNotifyFailsCleanlyWhenPeripheralRefusesState() {
    let h = BleServiceHarness()
    readySession(h)
    let notifyRef = ref(notifyCharUuid)

    let enableBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    setNotify(h, characteristicUuid: notifyCharUuid, enable: true) {
      enableBox.values.append($0)
    }
    h.onQueue {
      h.service.radioDidUpdateNotificationState(
        notifyRef,
        isNotifying: false,
        error: nil
      )
    }
    assertFailure(
      h.onQueue { enableBox.values.first },
      code: "setNotifyValue",
      messageContains: "enabled",
      details: deviceId
    )
    XCTAssertTrue(h.snapshot().notifyingRefs.isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }

  func testWriteCharacteristicReportsDisconnectedWhenMaximumWriteLengthIsZero() {
    let h = BleServiceHarness()
    readySession(h)
    h.radio.maximumWriteLengthHandler = { _, _ in 0 }

    for withoutResponse in [false, true] {
      let box = BleCompletionBox<Result<Bool, BleCentralError>>()
      write(h, value: Data([0x01, 0x02]), withoutResponse: withoutResponse) {
        box.values.append($0)
      }
      assertFailure(
        h.onQueue { box.values.first },
        code: "writeCharacteristic",
        messageEquals: "device is disconnected",
        details: deviceId
      )
    }
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
  }

  func testWithoutResponseWritePreservesFIFOWhenCreditReturnsBeforeReadyDrain() {
    let h = BleServiceHarness()
    readySession(h)
    let writeRef = ref(writeCharUuid)
    var canSend = false
    h.radio.canSendWithoutResponseHandler = { _ in canSend }

    let firstBox = BleCompletionBox<Result<Bool, BleCentralError>>()
    let secondBox = BleCompletionBox<Result<Bool, BleCentralError>>()

    // First write queues because transmit credit is unavailable.
    write(h, value: Data([0x01]), withoutResponse: true) {
      firstBox.values.append($0)
    }
    XCTAssertTrue(h.onQueue { h.radio.writeCalls }.isEmpty)
    XCTAssertEqual(h.snapshot().pendingOperationCount, 1)

    // Credit becomes available before peripheralIsReady drains write #1;
    // write #2 must queue behind write #1 rather than jumping ahead.
    canSend = true
    write(h, value: Data([0x02]), withoutResponse: true) {
      secondBox.values.append($0)
    }
    XCTAssertTrue(
      h.onQueue { h.radio.writeCalls }.isEmpty,
      "write #2 must not cut ahead of queued write #1"
    )
    XCTAssertEqual(h.snapshot().pendingOperationCount, 2)

    h.onQueue {
      h.service.radioIsReadyToSendWriteWithoutResponse(remoteId: deviceId)
    }
    assertSuccessBool(h.onQueue { firstBox.values.first })
    assertSuccessBool(h.onQueue { secondBox.values.first })
    XCTAssertEqual(h.onQueue { h.radio.writeCalls }, [
      BleTestRadio.WriteCall(ref: writeRef, value: Data([0x01]), withoutResponse: true),
      BleTestRadio.WriteCall(ref: writeRef, value: Data([0x02]), withoutResponse: true),
    ])
    XCTAssertEqual(h.snapshot().pendingOperationCount, 0)
  }
}
