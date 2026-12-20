import FlutterMacOS
import Foundation
import XCTest

@testable import Soundcore_Manager

/// Reply of the fake binary messenger.
private enum BleChannelReply {
  case value(Any?)
  case error(FlutterError)
  case notImplemented
  case noReply
  case noHandler
}

/// `FlutterBinaryMessenger` that keeps one handler per channel, records every
/// outbound message (method-channel pushes and event-channel envelopes) and
/// lets a test invoke either channel with a standard-codec call.
private final class BleRecordingMessenger: NSObject, FlutterBinaryMessenger {
  struct OutboundMethodCall {
    let channel: String
    let method: String
    let arguments: Any?
    let onMainThread: Bool
  }

  struct OutboundEvent {
    let channel: String
    let value: Any?
    let onMainThread: Bool
  }

  private let codec: FlutterMethodCodec = FlutterStandardMethodCodec.sharedInstance()
  private var handlers: [String: FlutterBinaryMessageHandler] = [:]
  private var connectionCounter = 0
  private(set) var registeredChannels: [String] = []
  private(set) var outboundMethodCalls: [OutboundMethodCall] = []
  private(set) var outboundEvents: [OutboundEvent] = []

  func send(onChannel channel: String, message: Data?) {
    recordOutbound(channel: channel, message: message)
  }

  func send(
    onChannel channel: String,
    message: Data?,
    binaryReply callback: FlutterBinaryReply?
  ) {
    recordOutbound(channel: channel, message: message)
    callback?(codec.encodeSuccessEnvelope(nil))
  }

  func setMessageHandlerOnChannel(
    _ channel: String,
    binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection {
    registeredChannels.append(channel)
    if let handler = handler {
      handlers[channel] = handler
    } else {
      handlers.removeValue(forKey: channel)
    }
    connectionCounter += 1
    return FlutterBinaryMessengerConnection(connectionCounter)
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}

  func methodCalls(_ method: String) -> [OutboundMethodCall] {
    outboundMethodCalls.filter { $0.method == method }
  }

  func clearOutbound() {
    outboundMethodCalls.removeAll()
    outboundEvents.removeAll()
  }

  func invoke(
    _ method: String,
    arguments: Any? = nil,
    on channel: String = BleChannel.channelName,
    timeout: TimeInterval = 2
  ) -> BleChannelReply {
    guard let handler = handlers[channel] else { return .noHandler }
    let message = codec.encode(
      FlutterMethodCall(methodName: method, arguments: arguments)
    )
    var outcome: BleChannelReply = .noReply
    handler(message) { [weak self] data in
      guard let self = self else { return }
      guard let data = data, !data.isEmpty else {
        outcome = .notImplemented
        return
      }
      let decoded = self.codec.decodeEnvelope(data)
      if let error = decoded as? FlutterError {
        outcome = .error(error)
      } else {
        outcome = .value(decoded)
      }
    }
    let deadline = Date().addingTimeInterval(timeout)
    while case .noReply = outcome, Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
    return outcome
  }

  func listen(timeout: TimeInterval = 2) -> BleChannelReply {
    invoke(
      "listen",
      arguments: nil,
      on: BleChannel.notificationChannelName,
      timeout: timeout
    )
  }

  func cancel(timeout: TimeInterval = 2) -> BleChannelReply {
    invoke(
      "cancel",
      arguments: nil,
      on: BleChannel.notificationChannelName,
      timeout: timeout
    )
  }

  private func recordOutbound(channel: String, message: Data?) {
    guard let message = message else { return }
    if channel == BleChannel.notificationChannelName {
      outboundEvents.append(
        OutboundEvent(
          channel: channel,
          value: codec.decodeEnvelope(message),
          onMainThread: Thread.isMainThread
        )
      )
    } else {
      let call = codec.decodeMethodCall(message)
      outboundMethodCalls.append(
        OutboundMethodCall(
          channel: channel,
          method: call.method,
          arguments: call.arguments,
          onMainThread: Thread.isMainThread
        )
      )
    }
  }
}

/// Thread-safe probe recording which queue ran radio/service construction,
/// radio state reads and event-sink assignments.
private final class BleQueueProbe {
  let key = DispatchSpecificKey<Bool>()
  private let lock = NSLock()
  private var factoryFlags: [Bool] = []
  private var stateFlags: [Bool] = []
  private var sinkFlags: [Bool] = []

  func isOnQueue() -> Bool {
    DispatchQueue.getSpecific(key: key) == true
  }

  func recordFactory() { record(&factoryFlags) }
  func recordStateRead() { record(&stateFlags) }
  func recordEventSinkSet() { record(&sinkFlags) }

  private func record(_ storage: inout [Bool]) {
    let onQueue = isOnQueue()
    lock.lock()
    storage.append(onQueue)
    lock.unlock()
  }

  private func snapshot(_ storage: inout [Bool]) -> [Bool] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  var factoryOnQueue: [Bool] { snapshot(&factoryFlags) }
  var stateReadsOnQueue: [Bool] { snapshot(&stateFlags) }
  var eventSinkSetsOnQueue: [Bool] { snapshot(&sinkFlags) }
}

/// Fake radio for channel tests: records calls and never creates a
/// CoreBluetooth object. Optional hooks let a test answer radio callbacks
/// synchronously on the BLE queue for request/response flows.
private final class BleChannelFakeRadio: BleRadio {
  struct NotifyCall: Equatable {
    let ref: BleCharacteristicRef
    let enabled: Bool
  }

  struct WriteCall: Equatable {
    let ref: BleCharacteristicRef
    let value: Data
    let withoutResponse: Bool
  }

  private let probe: BleQueueProbe?
  private var storedState: BleAdapterState

  weak var eventSink: BleRadioEventSink? {
    didSet { probe?.recordEventSinkSet() }
  }

  var state: BleAdapterState {
    get {
      probe?.recordStateRead()
      return storedState
    }
    set { storedState = newValue }
  }

  var factoryQueue: DispatchQueue?

  var connectHandler: (String) -> Bool = { _ in true }
  var maximumWriteLengthHandler: (String, Bool) -> Int = { _, _ in 512 }
  var canSendWithoutResponseHandler: (String) -> Bool = { _ in true }
  var systemDevicesHandler: (String) -> [String] = { _ in [] }

  var onDiscoverServices: ((String) -> Void)?
  var onSetNotify: ((BleCharacteristicRef, Bool) -> Void)?
  var onWrite: ((BleCharacteristicRef, Data, Bool) -> Void)?

  private(set) var startScanCalls: [Bool] = []
  private(set) var stopScanCount = 0
  private(set) var connectCalls: [String] = []
  private(set) var cancelConnectionCalls: [String] = []
  private(set) var discoverServicesCalls: [String] = []
  private(set) var setNotifyCalls: [NotifyCall] = []
  private(set) var writeCalls: [WriteCall] = []
  private(set) var systemConnectedCalls: [String] = []

  init(state: BleAdapterState = .on, probe: BleQueueProbe? = nil) {
    self.storedState = state
    self.probe = probe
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
    onDiscoverServices?(remoteId)
  }

  func setNotify(_ ref: BleCharacteristicRef, enabled: Bool) {
    setNotifyCalls.append(NotifyCall(ref: ref, enabled: enabled))
    onSetNotify?(ref, enabled)
  }

  func write(_ ref: BleCharacteristicRef, value: Data, withoutResponse: Bool) {
    writeCalls.append(
      WriteCall(ref: ref, value: value, withoutResponse: withoutResponse)
    )
    onWrite?(ref, value, withoutResponse)
  }

  func maximumWriteLength(remoteId: String, withoutResponse: Bool) -> Int {
    maximumWriteLengthHandler(remoteId, withoutResponse)
  }

  func canSendWriteWithoutResponse(remoteId: String) -> Bool {
    canSendWithoutResponseHandler(remoteId)
  }

  func systemConnectedRemoteIds(serviceUuid: String) -> [String] {
    systemConnectedCalls.append(serviceUuid)
    return systemDevicesHandler(serviceUuid)
  }

  func emit(_ body: (BleRadioEventSink) -> Void) {
    guard let queue = factoryQueue else {
      XCTFail("the fake radio was not created through the channel factory")
      return
    }
    queue.sync {
      guard let sink = eventSink else { return }
      body(sink)
    }
  }

  func emitUpdateState(_ state: BleAdapterState) {
    emit { $0.radioDidUpdateState(state) }
  }

  func emitDiscover(_ advertisement: BleAdvertisement) {
    emit { $0.radioDidDiscover(advertisement) }
  }

  func emitConnect(_ remoteId: String) {
    emit { $0.radioDidConnect(remoteId: remoteId) }
  }

  func emitDisconnect(
    _ remoteId: String,
    code: Int? = nil,
    description: String? = nil
  ) {
    emit {
      $0.radioDidDisconnect(remoteId: remoteId, code: code, description: description)
    }
  }
}

/// Owns one `BleChannel`, a per-channel recording messenger and the fake radio
/// factory. `install(messenger:)` runs in init and creates no radio until the
/// first legal call or event subscription. Timeouts and teardown grace checks
/// are captured by manual schedulers so tests fire them deterministically.
private final class BleChannelHarness {
  struct ScheduledTeardown {
    let work: DispatchWorkItem
    let delay: TimeInterval
  }

  struct ScheduledTimeout {
    let work: DispatchWorkItem
    let milliseconds: Int
  }

  private final class RadioBox {
    var radios: [BleChannelFakeRadio] = []
    var queueArgs: [DispatchQueue] = []
    var configuration: ((BleChannelFakeRadio) -> Void)?
    var teardowns: [ScheduledTeardown] = []
    var timeouts: [ScheduledTimeout] = []
  }

  let queue: DispatchQueue
  let probe: BleQueueProbe
  let messenger = BleRecordingMessenger()
  let channel: BleChannel
  private let box: RadioBox

  /// Applied to each radio inside the factory, so a test can configure a
  /// handler before the first legal call creates the radio.
  var radioConfiguration: ((BleChannelFakeRadio) -> Void)? {
    get { box.configuration }
    set { box.configuration = newValue }
  }

  var factoryCalls: Int { box.radios.count }
  var factoryQueues: [DispatchQueue] { box.queueArgs }
  var factoryOnQueue: [Bool] { probe.factoryOnQueue }
  var stateReadsOnQueue: [Bool] { probe.stateReadsOnQueue }
  var eventSinkSetsOnQueue: [Bool] { probe.eventSinkSetsOnQueue }
  var radio: BleChannelFakeRadio {
    guard let first = box.radios.first else {
      fatalError("the radio has not been created yet")
    }
    return first
  }

  var pendingTeardownDelays: [TimeInterval] {
    box.teardowns.map { $0.delay }
  }

  var pendingTeardownCancelled: [Bool] {
    box.teardowns.map { $0.work.isCancelled }
  }

  init(initialState: BleAdapterState = .on) {
    let queue = DispatchQueue(label: "ble.channel.tests.\(UUID().uuidString)")
    let probe = BleQueueProbe()
    queue.setSpecific(key: probe.key, value: true)
    self.queue = queue
    self.probe = probe
    let box = RadioBox()
    self.box = box
    let channel = BleChannel(queue: queue) { factoryQueue in
      probe.recordFactory()
      box.queueArgs.append(factoryQueue)
      let radio = BleChannelFakeRadio(state: initialState, probe: probe)
      radio.factoryQueue = factoryQueue
      box.configuration?(radio)
      box.radios.append(radio)
      return radio
    }
    channel.teardownScheduler = { work, delay in
      box.teardowns.append(ScheduledTeardown(work: work, delay: delay))
    }
    channel.serviceTimeoutScheduler = { work, milliseconds in
      box.timeouts.append(
        ScheduledTimeout(work: work, milliseconds: milliseconds)
      )
    }
    self.channel = channel
    channel.install(messenger: messenger)
  }

  func drainQueue() {
    queue.sync {}
  }

  func fireTeardowns() {
    let entries = box.teardowns
    box.teardowns.removeAll()
    for entry in entries where !entry.work.isCancelled {
      entry.work.perform()
    }
  }

  func pendingTimeoutMilliseconds() -> [Int] {
    queue.sync { box.timeouts.map { $0.milliseconds } }
  }

  func pendingTimeoutCancelled() -> [Bool] {
    queue.sync { box.timeouts.map { $0.work.isCancelled } }
  }

  func fireTimeouts() {
    queue.sync {
      let entries = box.timeouts
      box.timeouts.removeAll()
      for entry in entries where !entry.work.isCancelled {
        entry.work.perform()
      }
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

/// Flutter glue contract for `soundcore/ble` and
/// `soundcore/ble/notifications`: channel names, lazy service creation,
/// argument validation, method dispatch, payload shapes, EventChannel
/// notification batching, replay ordering and teardown after unsubscribe.
/// Every radio is a fake injected through `radioFactory`; no test creates a
/// central manager, prompts for Bluetooth or touches hardware.
final class BleChannelTests: XCTestCase {
  // MARK: - Fixtures

  private let deviceId = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
  private let otherId = "11111111-2222-3333-4444-555555555555"
  private let serviceUuid = "00007777-0000-1000-8000-00805f9b34fb"
  private let notifyCharUuid = "00009999-0000-1000-8000-00805f9b34fb"
  private let indicateCharUuid = "0000aaaa-0000-1000-8000-00805f9b34fb"
  private let writeCharUuid = "00008888-0000-1000-8000-00805f9b34fb"
  private let readCharUuid = "0000bbbb-0000-1000-8000-00805f9b34fb"
  private let unknownCharUuid = "0000cccc-0000-1000-8000-00805f9b34fb"

  private var standardServices: [BleServiceInfo] {
    [
      BleServiceInfo(
        uuid: serviceUuid,
        primary: true,
        characteristics: [
          BleCharacteristicInfo(
            uuid: notifyCharUuid,
            properties: BleCharacteristicProperties(notify: true)
          ),
          BleCharacteristicInfo(
            uuid: indicateCharUuid,
            properties: BleCharacteristicProperties(indicate: true)
          ),
          BleCharacteristicInfo(
            uuid: writeCharUuid,
            properties: BleCharacteristicProperties(
              read: true,
              write: true,
              writeWithoutResponse: true
            )
          ),
          BleCharacteristicInfo(
            uuid: readCharUuid,
            properties: BleCharacteristicProperties(read: true)
          ),
        ]
      ),
      BleServiceInfo(
        uuid: "0000ffff-0000-1000-8000-00805f9b34fb",
        primary: false,
        characteristics: []
      ),
    ]
  }

  // MARK: - Reply assertions

  private func assertSuccessBool(
    _ reply: BleChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    switch reply {
    case .value(let value):
      guard let flag = value as? Bool else {
        XCTFail(
          "expected a boolean result, got \(String(describing: value))",
          file: file,
          line: line
        )
        return
      }
      XCTAssertTrue(flag, file: file, line: line)
    case .error(let error):
      XCTFail(
        "expected true, got \(error.code): \(error.message ?? "")",
        file: file,
        line: line
      )
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a true reply, got \(reply)", file: file, line: line)
    }
  }

  private func assertSuccessNil(
    _ reply: BleChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    switch reply {
    case .value(let value):
      XCTAssertTrue(
        value == nil || value is NSNull,
        "expected a nil result, got \(String(describing: value))",
        file: file,
        line: line
      )
    case .error(let error):
      XCTFail(
        "expected nil, got \(error.code): \(error.message ?? "")",
        file: file,
        line: line
      )
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a nil reply, got \(reply)", file: file, line: line)
    }
  }

  private func assertSuccessDict(
    _ reply: BleChannelReply,
    equals expected: [String: Any],
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    switch reply {
    case .value(let value):
      guard let dictionary = value as? [String: Any] else {
        XCTFail(
          "expected a dictionary result, got \(String(describing: value))",
          file: file,
          line: line
        )
        return
      }
      XCTAssertEqual(
        dictionary as NSDictionary,
        expected as NSDictionary,
        file: file,
        line: line
      )
    case .error(let error):
      XCTFail(
        "expected a dictionary, got \(error.code): \(error.message ?? "")",
        file: file,
        line: line
      )
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a dictionary reply, got \(reply)", file: file, line: line)
    }
  }

  private func assertNotImplemented(
    _ reply: BleChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    if case .notImplemented = reply { return }
    XCTFail(
      "expected FlutterMethodNotImplemented, got \(reply)",
      file: file,
      line: line
    )
  }

  private func assertFlutterError(
    _ reply: BleChannelReply,
    code: String,
    messageEquals: String? = nil,
    messageContains: String? = nil,
    detailsEquals: String? = nil,
    detailsNil: Bool = false,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard case .error(let error) = reply else {
      XCTFail(
        "expected FlutterError \(code), got \(reply)",
        file: file,
        line: line
      )
      return
    }
    XCTAssertEqual(error.code, code, file: file, line: line)
    if let messageEquals = messageEquals {
      XCTAssertEqual(error.message, messageEquals, file: file, line: line)
    }
    if let messageContains = messageContains {
      XCTAssertTrue(
        (error.message ?? "").contains(messageContains),
        "message '\(error.message ?? "")' must contain '\(messageContains)'",
        file: file,
        line: line
      )
    }
    if let detailsEquals = detailsEquals {
      XCTAssertEqual(error.details as? String, detailsEquals, file: file, line: line)
    }
    if detailsNil {
      XCTAssertTrue(
        error.details == nil || error.details is NSNull,
        "expected nil details, got \(String(describing: error.details))",
        file: file,
        line: line
      )
    }
  }

  private func typedBytes(_ raw: Any?) -> Data? {
    if let typed = raw as? FlutterStandardTypedData {
      return typed.data as Data
    }
    if let data = raw as? Data {
      return data
    }
    return nil
  }

  /// Flushes already-enqueued main-queue blocks deterministically without
  /// fixed sleeps. Runs a few turns so follow-up blocks (for example a
  /// notification flush scheduled from the delivery block) also drain.
  private func drainMainQueue(turns: Int = 3) {
    for _ in 0..<turns {
      let drained = expectation(description: "main queue drained")
      DispatchQueue.main.async { drained.fulfill() }
      wait(for: [drained], timeout: 2)
    }
  }

  private func methodArguments(_ call: BleRecordingMessenger.OutboundMethodCall) -> [String: Any]? {
    call.arguments as? [String: Any]
  }

  // MARK: - Flow fixtures

  private func connectAndDiscover(
    _ h: BleChannelHarness,
    remoteId: String? = nil,
    services: [BleServiceInfo]? = nil
  ) {
    let id = remoteId ?? deviceId
    let tree = services ?? standardServices
    let connectReply = h.messenger.invoke(
      "connect",
      arguments: ["remote_id": id, "timeout_ms": 5_000]
    )
    assertSuccessBool(connectReply)
    let radio = h.radio
    radio.emitConnect(id)
    h.waitUntil {
      h.messenger.methodCalls("connectionStateChanged").contains { call in
        let arguments = self.methodArguments(call)
        return arguments?["state"] as? String == "connected"
          && arguments?["remote_id"] as? String == id
      }
    }
    radio.onDiscoverServices = { [weak radio] remote in
      radio?.eventSink?.radioDidDiscoverServices(
        remoteId: remote,
        services: tree,
        error: nil
      )
    }
    let discoverReply = h.messenger.invoke(
      "discoverServices",
      arguments: ["remote_id": id, "timeout_ms": 5_000]
    )
    if case .value(let value) = discoverReply, value is [String: Any] {
      // expected
    } else {
      XCTFail("fixture discovery must succeed, got \(discoverReply)")
    }
    radio.onDiscoverServices = nil
  }

  private func enableNotify(
    _ h: BleChannelHarness,
    remoteId: String? = nil,
    characteristicUuid: String? = nil,
    enable: Bool = true
  ) {
    let id = remoteId ?? deviceId
    let characteristic = characteristicUuid ?? notifyCharUuid
    let radio = h.radio
    radio.onSetNotify = { [weak radio] ref, enabled in
      radio?.eventSink?.radioDidUpdateNotificationState(
        ref,
        isNotifying: enabled,
        error: nil
      )
    }
    let reply = h.messenger.invoke(
      "setNotifyValue",
      arguments: [
        "remote_id": id,
        "service_uuid": self.serviceUuid,
        "characteristic_uuid": characteristic,
        "enable": enable,
        "timeout_ms": 5_000,
      ]
    )
    assertSuccessBool(reply)
    radio.onSetNotify = nil
  }

  // MARK: - Channel identity and lazy creation

  func testChannelNamesAndInstallRegisterBothChannelsWithoutCreatingTheRadio() {
    XCTAssertEqual(BleChannel.channelName, "soundcore/ble")
    XCTAssertEqual(BleChannel.notificationChannelName, "soundcore/ble/notifications")
    XCTAssertEqual(BleChannel.eventChannelName, "soundcore/ble/notifications")
    XCTAssertEqual(BleChannel.queueLabel, "io.github.lionelsy.d3200bridge.ble")
    XCTAssertEqual(BleChannel.teardownDelay, 1.0, accuracy: 0.0001)

    let h = BleChannelHarness()
    XCTAssertEqual(h.factoryCalls, 0, "install must not create the radio")
    XCTAssertEqual(
      Set(h.messenger.registeredChannels),
      Set([BleChannel.channelName, BleChannel.notificationChannelName])
    )
    XCTAssertEqual(h.messenger.registeredChannels.count, 2)
    XCTAssertTrue(h.messenger.outboundMethodCalls.isEmpty)
    XCTAssertTrue(h.messenger.outboundEvents.isEmpty)
  }

  func testUnknownMethodBadArgumentsAndEarlyUnsubscribeNeverCreateTheRadio() {
    let h = BleChannelHarness()
    let badArguments: [(String, Any?)] = [
      ("startScan", nil),
      ("startScan", ["timeout_ms": 10]),
      ("startScan", ["timeout_ms": -1, "allow_duplicates": true]),
      ("startScan", ["timeout_ms": "100", "allow_duplicates": true]),
      ("startScan", ["allow_duplicates": 1]),
      ("getSystemDevices", nil),
      ("getSystemDevices", ["with_services": "7777"]),
      ("getSystemDevices", ["with_services": ["not-a-uuid"]]),
      ("connect", nil),
      ("connect", ["remote_id": deviceId]),
      ("connect", ["remote_id": deviceId, "timeout_ms": "5"]),
      ("connect", ["remote_id": deviceId, "timeout_ms": -1]),
      ("connect", ["remote_id": deviceId, "timeout_ms": true]),
      ("connect", ["remote_id": 123, "timeout_ms": 1_000]),
      ("disconnect", nil),
      ("disconnect", ["remote_id": "not-a-uuid"]),
      ("disconnect", ["remote_id": 123]),
      ("discoverServices", ["remote_id": deviceId]),
      ("discoverServices", ["remote_id": "not-a-uuid", "timeout_ms": 1_000]),
      ("discoverServices", ["remote_id": deviceId, "timeout_ms": -1]),
      (
        "setNotifyValue",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": notifyCharUuid,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "setNotifyValue",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": notifyCharUuid,
          "enable": 1,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "setNotifyValue",
        [
          "remote_id": deviceId,
          "service_uuid": "not-a-uuid",
          "characteristic_uuid": notifyCharUuid,
          "enable": true,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "writeCharacteristic",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "without_response": false,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "writeCharacteristic",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": "abc",
          "without_response": false,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "writeCharacteristic",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": [1, 2],
          "without_response": false,
          "timeout_ms": 1_000,
        ]
      ),
      (
        "writeCharacteristic",
        [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": FlutterStandardTypedData(bytes: Data([0x01])),
          "timeout_ms": 1_000,
        ]
      ),
    ]

    for (method, arguments) in badArguments {
      assertFlutterError(
        h.messenger.invoke(method, arguments: arguments),
        code: "bad_args",
        messageEquals: "invalid arguments",
        detailsNil: true
      )
      XCTAssertEqual(
        h.factoryCalls,
        0,
        "\(method) with invalid arguments must not create a service"
      )
    }

    assertNotImplemented(h.messenger.invoke("unknownMethod"))
    assertNotImplemented(h.messenger.invoke("unknownMethod", arguments: ["x": 1]))
    XCTAssertEqual(h.factoryCalls, 0)

    // `unsubscribe` before creation is the one idempotent no-op.
    assertSuccessBool(h.messenger.invoke("unsubscribe"))
    XCTAssertTrue(h.pendingTeardownDelays.isEmpty)
    XCTAssertEqual(h.factoryCalls, 0)
    XCTAssertTrue(h.messenger.outboundMethodCalls.isEmpty)
  }

  func testFirstLegalMethodCreatesTheServiceOnceAndDefaultQueueIsNamed() {
    let h = BleChannelHarness()
    XCTAssertEqual(h.factoryCalls, 0)
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(h.factoryCalls, 1)
    XCTAssertEqual(h.factoryQueues.count, 1)
    XCTAssertEqual(h.factoryQueues.first?.label, h.queue.label)

    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    assertSuccessBool(
      h.messenger.invoke("stopScan")
    )
    XCTAssertEqual(
      h.factoryCalls,
      1,
      "later calls reuse the existing radio and service"
    )

    let messenger = BleRecordingMessenger()
    var capturedQueue: DispatchQueue?
    var radios: [BleChannelFakeRadio] = []
    let channel = BleChannel { queue in
      capturedQueue = queue
      let radio = BleChannelFakeRadio(state: .on)
      radio.factoryQueue = queue
      radios.append(radio)
      return radio
    }
    channel.install(messenger: messenger)
    XCTAssertNil(capturedQueue)
    assertSuccessDict(
      messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(capturedQueue?.label, "io.github.lionelsy.d3200bridge.ble")
    XCTAssertEqual(radios.count, 1)
    withExtendedLifetime(channel) {}
  }

  func testRadioAndServiceConstructionAndWiringRunOnTheBLEQueue() {
    let h = BleChannelHarness()
    XCTAssertEqual(h.factoryCalls, 0)
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(h.factoryOnQueue, [true])
    XCTAssertEqual(
      h.stateReadsOnQueue,
      [true],
      "BleCentralService.init must read radio.state on the BLE queue"
    )
    XCTAssertEqual(
      h.eventSinkSetsOnQueue,
      [true],
      "BleCentralService.init must attach radio.eventSink on the BLE queue"
    )
  }

  func testEventChannelListenCreatesTheServiceAndReturnsNoError() {
    let h = BleChannelHarness()
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(h.factoryCalls, 1)
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(h.factoryCalls, 1)
  }

  // MARK: - Adapter state and scanning

  func testGetAdapterStateAndAdapterStateChangedPush() {
    let h = BleChannelHarness()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )

    h.radio.emitUpdateState(.off)
    h.waitUntil { !h.messenger.methodCalls("adapterStateChanged").isEmpty }

    let pushes = h.messenger.methodCalls("adapterStateChanged")
    XCTAssertEqual(pushes.count, 1)
    XCTAssertEqual(pushes.first?.channel, BleChannel.channelName)
    XCTAssertEqual(pushes.first?.onMainThread, true)
    XCTAssertEqual(
      (pushes.first?.arguments as? [String: Any]) as NSDictionary?,
      ["state": "off"] as NSDictionary
    )

    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "off"]
    )
  }

  func testStartScanStopScanDispatchAndEventPayloads() {
    let h = BleChannelHarness()
    assertSuccessBool(
      h.messenger.invoke(
        "startScan",
        arguments: ["timeout_ms": NSNull(), "allow_duplicates": true]
      )
    )
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 1 }
    XCTAssertEqual(h.radio.startScanCalls, [true])
    var scanPush = h.messenger.methodCalls("scanStateChanged")[0]
    XCTAssertEqual(scanPush.channel, BleChannel.channelName)
    XCTAssertEqual(scanPush.onMainThread, true)
    XCTAssertEqual(
      (scanPush.arguments as? [String: Any]) as NSDictionary?,
      ["is_scanning": true, "scan_id": 1] as NSDictionary
    )

    assertSuccessBool(
      h.messenger.invoke(
        "startScan",
        arguments: ["allow_duplicates": false]
      )
    )
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 2 }
    XCTAssertEqual(h.radio.startScanCalls, [true, false])
    scanPush = h.messenger.methodCalls("scanStateChanged")[1]
    XCTAssertEqual(
      (scanPush.arguments as? [String: Any]) as NSDictionary?,
      ["is_scanning": true, "scan_id": 2] as NSDictionary
    )

    assertSuccessBool(h.messenger.invoke("stopScan"))
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 3 }
    XCTAssertEqual(h.radio.stopScanCount, 1)
    scanPush = h.messenger.methodCalls("scanStateChanged")[2]
    XCTAssertEqual(
      (scanPush.arguments as? [String: Any]) as NSDictionary?,
      ["is_scanning": false, "scan_id": 2] as NSDictionary
    )

    assertSuccessBool(h.messenger.invoke("stopScan"))
    XCTAssertEqual(h.radio.stopScanCount, 1)
    XCTAssertEqual(h.messenger.methodCalls("scanStateChanged").count, 3)
    XCTAssertTrue(
      h.messenger.outboundMethodCalls.allSatisfy { $0.onMainThread }
    )
  }

  func testStartScanTimeoutPushesScanStop() {
    let h = BleChannelHarness()
    assertSuccessBool(
      h.messenger.invoke(
        "startScan",
        arguments: ["timeout_ms": 40, "allow_duplicates": true]
      )
    )
    XCTAssertEqual(h.pendingTimeoutMilliseconds(), [40])
    h.fireTimeouts()
    h.waitUntil(timeout: 2) {
      h.messenger.methodCalls("scanStateChanged").contains { call in
        let arguments = self.methodArguments(call)
        return arguments?["is_scanning"] as? Bool == false
      }
    }
    XCTAssertEqual(h.radio.stopScanCount, 1)
    let stop = h.messenger.methodCalls("scanStateChanged").last
    XCTAssertEqual(
      (stop?.arguments as? [String: Any]) as NSDictionary?,
      ["is_scanning": false, "scan_id": 1] as NSDictionary
    )
  }

  func testScanResultPayloadShapeAndOptionalFields() {
    let h = BleChannelHarness()
    assertSuccessBool(
      h.messenger.invoke("startScan", arguments: ["allow_duplicates": true])
    )
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 1 }
    h.messenger.clearOutbound()

    let compactId = deviceId.lowercased().replacingOccurrences(of: "-", with: "")
    let rich = BleAdvertisement(
      remoteId: compactId,
      platformName: "soundcore Work",
      advName: "soundcore Work",
      connectable: true,
      rssi: -48,
      txPowerLevel: 3,
      manufacturerData: Data([0xAA, 0xBB, 0xCC]),
      serviceUuids: ["7777"],
      serviceData: ["180D": Data([0x01, 0x02])]
    )
    h.radio.emitDiscover(rich)
    h.waitUntil { h.messenger.methodCalls("scanResult").count == 1 }

    let first = h.messenger.methodCalls("scanResult")[0]
    XCTAssertEqual(first.channel, BleChannel.channelName)
    XCTAssertEqual(first.onMainThread, true)
    let firstArguments = methodArguments(first)
    XCTAssertEqual(firstArguments?["scan_id"] as? Int, 1)
    guard let advertisement = firstArguments?["advertisement"] as? [String: Any] else {
      return XCTFail("scanResult must carry an advertisement dictionary")
    }
    XCTAssertEqual(Set(advertisement.keys), Set([
      "remote_id",
      "platform_name",
      "adv_name",
      "connectable",
      "rssi",
      "tx_power_level",
      "manufacturer_data",
      "service_uuids",
      "service_data",
    ]))
    XCTAssertEqual(advertisement["remote_id"] as? String, deviceId)
    XCTAssertEqual(advertisement["platform_name"] as? String, "soundcore Work")
    XCTAssertEqual(advertisement["adv_name"] as? String, "soundcore Work")
    XCTAssertEqual(advertisement["connectable"] as? Bool, true)
    XCTAssertEqual(advertisement["rssi"] as? Int, -48)
    XCTAssertEqual(advertisement["tx_power_level"] as? Int, 3)
    XCTAssertEqual(
      advertisement["service_uuids"] as? [String],
      [serviceUuid]
    )
    guard let manufacturer = advertisement["manufacturer_data"] as? FlutterStandardTypedData else {
      return XCTFail("manufacturer_data must be FlutterStandardTypedData")
    }
    XCTAssertEqual(manufacturer.data as Data, Data([0xAA, 0xBB, 0xCC]))
    guard let serviceData = advertisement["service_data"] as? [String: Any] else {
      return XCTFail("service_data must be a dictionary")
    }
    let serviceDataUuid = "0000180d-0000-1000-8000-00805f9b34fb"
    XCTAssertEqual(Array(serviceData.keys), [serviceDataUuid])
    XCTAssertEqual(
      typedBytes(serviceData[serviceDataUuid]),
      Data([0x01, 0x02])
    )
    XCTAssertNotNil(serviceData[serviceDataUuid] as? FlutterStandardTypedData)

    let minimal = BleAdvertisement(
      remoteId: otherId,
      connectable: false,
      rssi: -90
    )
    h.radio.emitDiscover(minimal)
    h.waitUntil { h.messenger.methodCalls("scanResult").count == 2 }
    let secondArguments = methodArguments(h.messenger.methodCalls("scanResult")[1])
    XCTAssertEqual(secondArguments?["scan_id"] as? Int, 1)
    guard let minimalAdvertisement = secondArguments?["advertisement"] as? [String: Any] else {
      return XCTFail("scanResult must carry an advertisement dictionary")
    }
    XCTAssertEqual(Set(minimalAdvertisement.keys), Set([
      "remote_id",
      "connectable",
      "rssi",
      "service_uuids",
      "service_data",
    ]))
    XCTAssertEqual(minimalAdvertisement["remote_id"] as? String, otherId)
    XCTAssertEqual(minimalAdvertisement["connectable"] as? Bool, false)
    XCTAssertEqual(minimalAdvertisement["rssi"] as? Int, -90)
  }

  // MARK: - System devices

  func testGetSystemDevicesDispatchAndPoweredOffError() {
    let h = BleChannelHarness()
    let id = deviceId
    let service = serviceUuid
    h.radioConfiguration = { radio in
      radio.systemDevicesHandler = { uuid in
        uuid == service ? [id.lowercased()] : []
      }
    }
    assertSuccessDict(
      h.messenger.invoke("getSystemDevices", arguments: ["with_services": ["7777"]]),
      equals: ["devices": [["remote_id": id]]]
    )
    XCTAssertEqual(h.radio.systemConnectedCalls, [serviceUuid])
    XCTAssertEqual(h.factoryCalls, 1)

    let off = BleChannelHarness(initialState: .off)
    assertFlutterError(
      off.messenger.invoke(
        "getSystemDevices",
        arguments: ["with_services": [serviceUuid]]
      ),
      code: "getSystemDevices",
      messageContains: "bluetooth must be turned on",
      detailsNil: true
    )
    XCTAssertTrue(off.radio.systemConnectedCalls.isEmpty)
  }

  // MARK: - Connections

  func testConnectDisconnectDispatchAndConnectionStatePayloads() {
    let h = BleChannelHarness()
    let compact = deviceId.lowercased().replacingOccurrences(of: "-", with: "")
    assertSuccessBool(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": compact, "timeout_ms": 5_000]
      )
    )
    XCTAssertEqual(h.radio.connectCalls, [deviceId])
    h.messenger.clearOutbound()

    h.radio.emitConnect(deviceId)
    h.waitUntil { h.messenger.methodCalls("connectionStateChanged").count == 1 }
    let connected = h.messenger.methodCalls("connectionStateChanged")[0]
    XCTAssertEqual(connected.channel, BleChannel.channelName)
    XCTAssertEqual(connected.onMainThread, true)
    XCTAssertEqual(
      (connected.arguments as? [String: Any]) as NSDictionary?,
      ["remote_id": deviceId, "state": "connected"] as NSDictionary
    )

    // Connecting while already connected is idempotent and pushes nothing.
    assertSuccessBool(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": deviceId, "timeout_ms": 5_000]
      )
    )
    XCTAssertEqual(h.radio.connectCalls, [deviceId])
    XCTAssertEqual(h.messenger.methodCalls("connectionStateChanged").count, 1)

    h.messenger.clearOutbound()
    assertSuccessBool(
      h.messenger.invoke("disconnect", arguments: ["remote_id": deviceId])
    )
    XCTAssertEqual(h.radio.cancelConnectionCalls, [deviceId])
    XCTAssertTrue(h.messenger.methodCalls("connectionStateChanged").isEmpty)

    h.radio.emitDisconnect(deviceId, code: 7, description: "peer closed")
    h.waitUntil { h.messenger.methodCalls("connectionStateChanged").count == 1 }
    let disconnected = h.messenger.methodCalls("connectionStateChanged")[0]
    XCTAssertEqual(disconnected.onMainThread, true)
    XCTAssertEqual(
      (disconnected.arguments as? [String: Any]) as NSDictionary?,
      [
        "remote_id": deviceId,
        "state": "disconnected",
        "disconnect_code": 7,
        "disconnect_description": "peer closed",
      ] as NSDictionary
    )
  }

  func testConnectBusinessErrorsMapToFlutterErrors() {
    let h = BleChannelHarness()
    h.radioConfiguration = { radio in
      radio.connectHandler = { _ in false }
    }
    assertFlutterError(
      h.messenger.invoke(
        "connect",
        arguments: [
          "remote_id": deviceId.lowercased().replacingOccurrences(of: "-", with: ""),
          "timeout_ms": 5_000,
        ]
      ),
      code: "connect",
      messageEquals: "Peripheral not found",
      detailsEquals: deviceId
    )

    assertFlutterError(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": "not-a-uuid", "timeout_ms": 5_000]
      ),
      code: "connect",
      messageEquals: "invalid remoteId",
      detailsEquals: "not-a-uuid"
    )
    XCTAssertEqual(h.factoryCalls, 1)
  }

  // MARK: - GATT discovery

  func testDiscoverServicesReturnsFullTreeAndMapsErrors() {
    let h = BleChannelHarness()
    let id = deviceId
    let tree = standardServices
    assertSuccessBool(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": id, "timeout_ms": 5_000]
      )
    )
    let radio = h.radio
    radio.maximumWriteLengthHandler = { _, withoutResponse in
      withoutResponse ? 185 : 182
    }
    radio.emitConnect(id)
    h.waitUntil { h.messenger.methodCalls("connectionStateChanged").count == 1 }
    radio.onDiscoverServices = { [weak radio] remote in
      radio?.eventSink?.radioDidDiscoverServices(
        remoteId: remote,
        services: tree,
        error: nil
      )
    }
    let reply = h.messenger.invoke(
      "discoverServices",
      arguments: ["remote_id": id, "timeout_ms": 5_000]
    )
    assertSuccessDict(
      reply,
      equals: [
        "remote_id": id,
        "mtu": 185,
        "services": [
          [
            "uuid": serviceUuid,
            "primary": true,
            "characteristics": [
              [
                "uuid": notifyCharUuid,
                "properties": [
                  "read": false,
                  "write": false,
                  "write_without_response": false,
                  "notify": true,
                  "indicate": false,
                ],
              ],
              [
                "uuid": indicateCharUuid,
                "properties": [
                  "read": false,
                  "write": false,
                  "write_without_response": false,
                  "notify": false,
                  "indicate": true,
                ],
              ],
              [
                "uuid": writeCharUuid,
                "properties": [
                  "read": true,
                  "write": true,
                  "write_without_response": true,
                  "notify": false,
                  "indicate": false,
                ],
              ],
              [
                "uuid": readCharUuid,
                "properties": [
                  "read": true,
                  "write": false,
                  "write_without_response": false,
                  "notify": false,
                  "indicate": false,
                ],
              ],
            ],
          ]
        ],
      ]
    )
    XCTAssertEqual(h.radio.discoverServicesCalls, [id])

    radio.onDiscoverServices = { [weak radio] remote in
      radio?.eventSink?.radioDidDiscoverServices(
        remoteId: remote,
        services: nil,
        error: BleRadioFailure(code: 10, message: "gatt failed")
      )
    }
    assertFlutterError(
      h.messenger.invoke(
        "discoverServices",
        arguments: ["remote_id": id, "timeout_ms": 5_000]
      ),
      code: "discoverServices",
      messageEquals: "gatt failed",
      detailsEquals: id
    )

    let fresh = BleChannelHarness()
    assertFlutterError(
      fresh.messenger.invoke(
        "discoverServices",
        arguments: ["remote_id": id, "timeout_ms": 5_000]
      ),
      code: "discoverServices",
      messageEquals: "device is disconnected",
      detailsEquals: id
    )
    XCTAssertTrue(fresh.radio.discoverServicesCalls.isEmpty)
  }

  // MARK: - Notifications and writes

  func testSetNotifyValueDispatchesAndMapsErrors() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )

    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    XCTAssertEqual(h.radio.setNotifyCalls, [
      BleChannelFakeRadio.NotifyCall(ref: notifyRef, enabled: true)
    ])

    enableNotify(h, characteristicUuid: notifyCharUuid, enable: false)
    XCTAssertEqual(h.radio.setNotifyCalls.last, BleChannelFakeRadio.NotifyCall(
      ref: notifyRef,
      enabled: false
    ))

    let radio = h.radio
    radio.onSetNotify = { [weak radio] ref, _ in
      radio?.eventSink?.radioDidUpdateNotificationState(
        ref,
        isNotifying: false,
        error: BleRadioFailure(code: 3, message: "notify denied")
      )
    }
    assertFlutterError(
      h.messenger.invoke(
        "setNotifyValue",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": "9999",
          "enable": true,
          "timeout_ms": 5_000,
        ]
      ),
      code: "setNotifyValue",
      messageEquals: "notify denied",
      detailsEquals: deviceId
    )
    radio.onSetNotify = nil

    assertFlutterError(
      h.messenger.invoke(
        "setNotifyValue",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": "7777",
          "characteristic_uuid": readCharUuid,
          "enable": true,
          "timeout_ms": 5_000,
        ]
      ),
      code: "setNotifyValue",
      messageContains: "does not support notify or indicate",
      detailsEquals: deviceId
    )
  }

  func testWriteCharacteristicDispatchesBinaryValuesAndMapsErrors() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    let writeRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: writeCharUuid
    )
    let radio = h.radio
    radio.maximumWriteLengthHandler = { _, _ in 32 }

    radio.onWrite = { [weak radio] ref, _, _ in
      radio?.eventSink?.radioDidWriteValue(ref, error: nil)
    }
    assertSuccessBool(
      h.messenger.invoke(
        "writeCharacteristic",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": "7777",
          "characteristic_uuid": "8888",
          "value": FlutterStandardTypedData(bytes: Data([0x01, 0x02, 0x03])),
          "without_response": false,
          "timeout_ms": 5_000,
        ]
      )
    )
    XCTAssertEqual(h.radio.writeCalls.first, BleChannelFakeRadio.WriteCall(
      ref: writeRef,
      value: Data([0x01, 0x02, 0x03]),
      withoutResponse: false
    ))
    radio.onWrite = nil

    radio.canSendWithoutResponseHandler = { _ in true }
    assertSuccessBool(
      h.messenger.invoke(
        "writeCharacteristic",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": FlutterStandardTypedData(bytes: Data([0x04, 0x05])),
          "without_response": true,
          "timeout_ms": 5_000,
        ]
      )
    )
    XCTAssertEqual(h.radio.writeCalls.last, BleChannelFakeRadio.WriteCall(
      ref: writeRef,
      value: Data([0x04, 0x05]),
      withoutResponse: true
    ))

    radio.maximumWriteLengthHandler = { _, _ in 2 }
    assertFlutterError(
      h.messenger.invoke(
        "writeCharacteristic",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": FlutterStandardTypedData(bytes: Data([0x01, 0x02, 0x03])),
          "without_response": false,
          "timeout_ms": 5_000,
        ]
      ),
      code: "writeCharacteristic",
      messageEquals: "write payload too large: 3 bytes exceeds 2 bytes (withResponse)",
      detailsEquals: deviceId
    )
    XCTAssertEqual(h.radio.writeCalls.count, 2)

    radio.maximumWriteLengthHandler = { _, _ in 32 }
    radio.onWrite = { [weak radio] ref, _, _ in
      radio?.eventSink?.radioDidWriteValue(
        ref,
        error: BleRadioFailure(code: 5, message: "write rejected")
      )
    }
    assertFlutterError(
      h.messenger.invoke(
        "writeCharacteristic",
        arguments: [
          "remote_id": deviceId,
          "service_uuid": serviceUuid,
          "characteristic_uuid": writeCharUuid,
          "value": FlutterStandardTypedData(bytes: Data([0x06])),
          "without_response": false,
          "timeout_ms": 5_000,
        ]
      ),
      code: "writeCharacteristic",
      messageEquals: "write rejected",
      detailsEquals: deviceId
    )
    radio.onWrite = nil
  }

  // MARK: - Subscribe replay

  func testSubscribeReplayWithNoConnectionReportsOnlyAdapterState() {
    let h = BleChannelHarness()
    assertSuccessBool(h.messenger.invoke("subscribe"))
    XCTAssertTrue(
      h.messenger.outboundMethodCalls.isEmpty,
      "the subscribe reply must be sent before the replay"
    )
    h.waitUntil { h.messenger.outboundMethodCalls.count == 1 }
    let push = h.messenger.outboundMethodCalls[0]
    XCTAssertEqual(push.method, "adapterStateChanged")
    XCTAssertEqual(push.channel, BleChannel.channelName)
    XCTAssertEqual(push.onMainThread, true)
    XCTAssertEqual(
      (push.arguments as? [String: Any]) as NSDictionary?,
      ["state": "on"] as NSDictionary
    )
  }

  func testSubscribeRepliesBeforeReplayEvents() {
    let h = BleChannelHarness()
    let id = deviceId
    assertSuccessBool(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": id, "timeout_ms": 5_000]
      )
    )
    h.radio.emitConnect(id)
    h.waitUntil { h.messenger.methodCalls("connectionStateChanged").count == 1 }
    assertSuccessBool(
      h.messenger.invoke("startScan", arguments: ["allow_duplicates": true])
    )
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 1 }
    h.messenger.clearOutbound()

    assertSuccessBool(h.messenger.invoke("subscribe"))
    XCTAssertTrue(
      h.messenger.outboundMethodCalls.isEmpty,
      "the subscribe reply must be sent before any replay event"
    )

    h.waitUntil { h.messenger.outboundMethodCalls.count == 3 }
    let pushes = h.messenger.outboundMethodCalls
    XCTAssertEqual(
      pushes.map { $0.method },
      ["adapterStateChanged", "connectionStateChanged", "scanStateChanged"]
    )
    XCTAssertTrue(pushes.allSatisfy { $0.channel == BleChannel.channelName })
    XCTAssertTrue(pushes.allSatisfy { $0.onMainThread })
    XCTAssertEqual(
      (pushes[0].arguments as? [String: Any]) as NSDictionary?,
      ["state": "on"] as NSDictionary
    )
    XCTAssertEqual(
      (pushes[1].arguments as? [String: Any]) as NSDictionary?,
      ["remote_id": id, "state": "connected"] as NSDictionary
    )
    XCTAssertEqual(
      (pushes[2].arguments as? [String: Any]) as NSDictionary?,
      ["is_scanning": true, "scan_id": 1] as NSDictionary
    )
  }

  // MARK: - Notification EventChannel

  func testNotificationEventChannelBatchesEntriesInArrivalOrder() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    enableNotify(h, characteristicUuid: indicateCharUuid, enable: true)
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(h.factoryCalls, 1, "listening reuses the created service")
    h.messenger.clearOutbound()

    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )
    let indicateRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: indicateCharUuid
    )
    let firstBytes = Data([0x01, 0x02])
    let secondBytes = Data([0x03, 0x04, 0x05])
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: firstBytes)
      sink.radioDidUpdateValue(indicateRef, value: secondBytes)
    }

    h.waitUntil { h.messenger.outboundEvents.count == 1 }
    let event = h.messenger.outboundEvents[0]
    XCTAssertEqual(event.channel, BleChannel.notificationChannelName)
    XCTAssertEqual(event.onMainThread, true)
    guard let entries = event.value as? [[String: Any]] else {
      return XCTFail("the notification event must be a list of dictionaries")
    }
    XCTAssertEqual(entries.count, 2)
    let expectedKeys: Set<String> = [
      "remote_id",
      "service_uuid",
      "characteristic_uuid",
      "value",
    ]
    XCTAssertEqual(Set(entries[0].keys), expectedKeys)
    XCTAssertEqual(Set(entries[1].keys), expectedKeys)
    XCTAssertEqual(entries[0]["remote_id"] as? String, deviceId)
    XCTAssertEqual(entries[0]["service_uuid"] as? String, serviceUuid)
    XCTAssertEqual(entries[0]["characteristic_uuid"] as? String, notifyCharUuid)
    XCTAssertNotNil(entries[0]["value"] as? FlutterStandardTypedData)
    XCTAssertEqual(typedBytes(entries[0]["value"]), firstBytes)
    XCTAssertEqual(entries[1]["remote_id"] as? String, deviceId)
    XCTAssertEqual(entries[1]["service_uuid"] as? String, serviceUuid)
    XCTAssertEqual(entries[1]["characteristic_uuid"] as? String, indicateCharUuid)
    XCTAssertNotNil(entries[1]["value"] as? FlutterStandardTypedData)
    XCTAssertEqual(typedBytes(entries[1]["value"]), secondBytes)
    XCTAssertTrue(h.messenger.outboundMethodCalls.isEmpty)

    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0x06]))
    }
    h.waitUntil { h.messenger.outboundEvents.count == 2 }
    let secondEvent = h.messenger.outboundEvents[1]
    guard let secondEntries = secondEvent.value as? [[String: Any]] else {
      return XCTFail("the second notification event must be a list")
    }
    XCTAssertEqual(secondEntries.count, 1)
    XCTAssertEqual(typedBytes(secondEntries[0]["value"]), Data([0x06]))
  }

  func testDisconnectDiscardsPendingNotificationsForThatRemote() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    assertSuccessNil(h.messenger.listen())
    h.messenger.clearOutbound()

    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )
    // The queued notification batch belongs to the old link; the disconnect
    // event pushed right after it must drop the batch before its flush runs.
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0x01, 0x02]))
      sink.radioDidDisconnect(
        remoteId: self.deviceId,
        code: 19,
        description: "peer terminated"
      )
    }
    h.waitUntil {
      h.messenger.methodCalls("connectionStateChanged").contains { call in
        let arguments = self.methodArguments(call)
        return arguments?["state"] as? String == "disconnected"
          && arguments?["remote_id"] as? String == self.deviceId
      }
    }
    drainMainQueue()
    XCTAssertTrue(
      h.messenger.outboundEvents.isEmpty,
      "pending notifications for the disconnected remote must be discarded"
    )
  }

  func testNotificationsWithoutListenerAreDroppedAndDeliveredAfterListen() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )

    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0x01]))
    }
    h.drainQueue()
    drainMainQueue()
    XCTAssertTrue(
      h.messenger.outboundEvents.isEmpty,
      "notifications without an event sink are dropped"
    )

    assertSuccessNil(h.messenger.listen())
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0x02]))
    }
    h.waitUntil { h.messenger.outboundEvents.count == 1 }
    let entries = h.messenger.outboundEvents[0].value as? [[String: Any]]
    XCTAssertEqual(entries?.count, 1)
    XCTAssertEqual(typedBytes(entries?.first?["value"]), Data([0x02]))

    assertSuccessNil(h.messenger.cancel())
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0x03]))
    }
    h.drainQueue()
    drainMainQueue()
    XCTAssertEqual(
      h.messenger.outboundEvents.count,
      1,
      "a cancelled event channel receives nothing"
    )
  }

  func testFirstListenDoesNotDeliverNotificationEmittedWithoutListener() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )

    // Emit while nobody listens, then attach a listener before the main
    // queue runs any delivery hop. The pre-listen batch must stay dropped.
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0xAA]))
    }
    assertSuccessNil(h.messenger.listen())
    h.drainQueue()
    drainMainQueue()
    XCTAssertTrue(
      h.messenger.outboundEvents.isEmpty,
      "a notification emitted without a listener must not reach a later listener"
    )

    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0xBB]))
    }
    h.waitUntil { h.messenger.outboundEvents.count == 1 }
    let entries = h.messenger.outboundEvents[0].value as? [[String: Any]]
    XCTAssertEqual(entries?.count, 1)
    XCTAssertEqual(typedBytes(entries?.first?["value"]), Data([0xBB]))
  }

  func testCancelThenReListenDropsNotificationEmittedWhileCancelled() {
    let h = BleChannelHarness()
    connectAndDiscover(h)
    enableNotify(h, characteristicUuid: notifyCharUuid, enable: true)
    let notifyRef = BleCharacteristicRef(
      remoteId: deviceId,
      serviceUuid: serviceUuid,
      characteristicUuid: notifyCharUuid
    )

    assertSuccessNil(h.messenger.listen())
    assertSuccessNil(h.messenger.cancel())
    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0xCC]))
    }
    assertSuccessNil(h.messenger.listen())
    h.drainQueue()
    drainMainQueue()
    XCTAssertTrue(
      h.messenger.outboundEvents.isEmpty,
      "a notification emitted while cancelled must not reach a re-listener"
    )

    h.radio.emit { sink in
      sink.radioDidUpdateValue(notifyRef, value: Data([0xDD]))
    }
    h.waitUntil { h.messenger.outboundEvents.count == 1 }
    let entries = h.messenger.outboundEvents[0].value as? [[String: Any]]
    XCTAssertEqual(entries?.count, 1)
    XCTAssertEqual(typedBytes(entries?.first?["value"]), Data([0xDD]))
  }

  // MARK: - Teardown after unsubscribe / cancel

  func testUnsubscribeTeardownWaitsOneSecondThenShutsDownAndAllowsRecreation() {
    let h = BleChannelHarness()
    let id = deviceId
    assertSuccessBool(
      h.messenger.invoke(
        "connect",
        arguments: ["remote_id": id, "timeout_ms": 5_000]
      )
    )
    h.radio.emitConnect(id)
    h.waitUntil { h.messenger.methodCalls("connectionStateChanged").count == 1 }
    assertSuccessBool(
      h.messenger.invoke("startScan", arguments: ["allow_duplicates": true])
    )
    h.waitUntil { h.messenger.methodCalls("scanStateChanged").count == 1 }
    XCTAssertEqual(h.radio.startScanCalls, [true])
    XCTAssertEqual(h.factoryCalls, 1)

    assertSuccessBool(h.messenger.invoke("unsubscribe"))
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])
    h.drainQueue()
    XCTAssertEqual(
      h.queue.sync { h.radio.stopScanCount },
      0,
      "teardown must wait for the grace period"
    )
    XCTAssertTrue(h.queue.sync { h.radio.cancelConnectionCalls.isEmpty })

    h.fireTeardowns()
    h.drainQueue()
    XCTAssertEqual(h.queue.sync { h.radio.stopScanCount }, 1)
    XCTAssertEqual(
      h.queue.sync { h.radio.cancelConnectionCalls },
      [id]
    )
    XCTAssertTrue(h.queue.sync { h.radio.eventSink == nil })
    XCTAssertEqual(h.factoryCalls, 1)

    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(
      h.factoryCalls,
      2,
      "a later legal call creates a fresh radio and service"
    )
  }

  func testEventChannelCancelTeardownWaitsForTheGracePeriod() {
    let h = BleChannelHarness()
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(h.factoryCalls, 1)
    assertSuccessNil(h.messenger.cancel())
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])

    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(h.factoryCalls, 1, "still inside the grace period")

    h.fireTeardowns()
    h.drainQueue()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(h.factoryCalls, 2)
  }

  func testListenerPreventsTeardownAndReListenCancelsTheTimer() {
    let h = BleChannelHarness()
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(h.factoryCalls, 1)

    assertSuccessBool(h.messenger.invoke("unsubscribe"))
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])
    h.fireTeardowns()
    h.drainQueue()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(
      h.factoryCalls,
      1,
      "an active notification listener keeps the service alive"
    )

    assertSuccessNil(h.messenger.cancel())
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])
    assertSuccessNil(h.messenger.listen())
    XCTAssertEqual(
      h.pendingTeardownCancelled,
      [true],
      "listening again cancels the pending teardown"
    )
    h.fireTeardowns()
    h.drainQueue()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(
      h.factoryCalls,
      1,
      "listening again cancels the pending teardown"
    )

    assertSuccessNil(h.messenger.cancel())
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])
    h.fireTeardowns()
    h.drainQueue()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(h.factoryCalls, 2)
  }

  func testResubscribeCancelsPendingTeardown() {
    let h = BleChannelHarness()
    assertSuccessBool(h.messenger.invoke("subscribe"))
    XCTAssertEqual(h.factoryCalls, 1)
    assertSuccessBool(h.messenger.invoke("unsubscribe"))
    XCTAssertEqual(h.pendingTeardownDelays, [BleChannel.teardownDelay])
    assertSuccessBool(h.messenger.invoke("subscribe"))
    XCTAssertEqual(h.pendingTeardownCancelled, [true])
    h.fireTeardowns()
    h.drainQueue()
    assertSuccessDict(
      h.messenger.invoke("getAdapterState"),
      equals: ["state": "on"]
    )
    XCTAssertEqual(
      h.factoryCalls,
      1,
      "subscribing again cancels the pending teardown"
    )
  }
}
