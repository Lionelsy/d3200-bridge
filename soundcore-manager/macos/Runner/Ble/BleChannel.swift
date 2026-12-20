import FlutterMacOS
import Foundation

/// `soundcore/ble` (MethodChannel) and `soundcore/ble/notifications`
/// (EventChannel): the Flutter glue in front of the native CoreBluetooth stack.
///
/// Threading:
/// - Flutter platform calls and callbacks (method handler, stream handler,
///   replies, `invokeMethod` and the event sink) run on the main thread.
///   Callbacks from `BleCentralService` arrive on the dedicated BLE queue and
///   hop here through `deliverOnMain` before touching any Flutter object or
///   main-confined channel state.
/// - `BleCentralService` and `CoreBluetoothRadio` are created lazily through
///   `radioFactory` the first time a legal BLE method call or the notification
///   stream is used. `install(messenger:)` only registers both channels; it
///   creates no radio or central manager, so launch and app-hosted tests never
///   trigger Bluetooth.
///
/// Logging only mentions state transitions and error codes; characteristic
/// values, writes and notifications are never logged.
final class BleChannel: NSObject, FlutterStreamHandler {
  static let channelName = "soundcore/ble"
  static let notificationChannelName = "soundcore/ble/notifications"
  /// Alias matching the EventChannel terminology.
  static let eventChannelName = "soundcore/ble/notifications"
  static let queueLabel = "io.github.lionelsy.d3200bridge.ble"
  /// Grace period after `unsubscribe` / EventChannel `onCancel` before an
  /// unused service is shut down.
  static let teardownDelay: TimeInterval = 1.0

  private let queue: DispatchQueue
  private let radioFactory: (DispatchQueue) -> BleRadio

  // Main-thread-confined state.
  private var channel: FlutterMethodChannel?
  private var notificationChannel: FlutterEventChannel?
  private var service: BleCentralService?
  private var serviceToken = 0
  private var subscribed = false
  private var replayGeneration = 0
  private var notificationSink: FlutterEventSink?
  private var pendingNotifications: [BleNotification] = []
  private var notificationFlushScheduled = false
  private var pendingNotificationEpoch: Int?
  private var mainListenerEpoch = 0
  private var teardownWorkItem: DispatchWorkItem?

  // BLE-queue-confined listener state. onListen/onCancel mutate it through
  // queue.sync so notification arrival and flush on the BLE queue are strictly
  // ordered with listener attach/detach.
  private var listenerEpoch = 0
  private var listenerAttached = false

  init(
    queue: DispatchQueue = DispatchQueue(
      label: BleChannel.queueLabel,
      qos: .userInitiated
    ),
    radioFactory: @escaping (DispatchQueue) -> BleRadio = {
      CoreBluetoothRadio(queue: $0)
    }
  ) {
    self.queue = queue
    self.radioFactory = radioFactory
    super.init()
  }

  deinit {
    teardownWorkItem?.cancel()
  }

  /// Test seam: schedules the teardown recheck after the grace period.
  /// Production dispatches the work item on the main queue after
  /// `teardownDelay` seconds.
  var teardownScheduler: (DispatchWorkItem, TimeInterval) -> Void = {
    work,
    delay in
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Test seam: timeout scheduler handed to the created `BleCentralService`.
  /// Production keeps the service default (`queue.asyncAfter`).
  var serviceTimeoutScheduler: ((DispatchWorkItem, Int) -> Void)?

  /// Registers both channels and retains them. Deliberately creates neither
  /// the radio nor the central manager.
  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    let streamChannel = FlutterEventChannel(
      name: Self.notificationChannelName,
      binaryMessenger: messenger
    )
    streamChannel.setStreamHandler(self)
    channel = methodChannel
    notificationChannel = streamChannel
  }

  // MARK: - FlutterStreamHandler

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    notificationSink = events
    mainListenerEpoch = updateListenerOnQueue(attached: true)
    cancelTeardownCheck()
    _ = ensureService()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    notificationSink = nil
    mainListenerEpoch = updateListenerOnQueue(attached: false)
    pendingNotifications.removeAll()
    pendingNotificationEpoch = nil
    if service != nil {
      scheduleTeardownCheck()
    }
    return nil
  }

  // MARK: - Method channel dispatch

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    deliverOnMain { [weak self] in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch Self.parse(method: call.method, arguments: call.arguments) {
      case .notImplemented:
        result(FlutterMethodNotImplemented)
      case .badArguments:
        result(FlutterError(
          code: "bad_args",
          message: "invalid arguments",
          details: nil
        ))
      case let .call(parsed):
        self.execute(parsed, result: result)
      }
    }
  }

  private func execute(_ parsed: ParsedCall, result: @escaping FlutterResult) {
    switch parsed {
    case .subscribe:
      cancelTeardownCheck()
      subscribed = true
      let service = ensureService()
      replayGeneration += 1
      let generation = replayGeneration
      let token = serviceToken
      // Reply first: the replay events must arrive after the subscribe reply.
      result(true)
      service.subscriptionReplayEvents { [weak self] events in
        guard let self else { return }
        self.deliverReplay(events, token: token, generation: generation)
      }
    case .unsubscribe:
      cancelTeardownCheck()
      subscribed = false
      replayGeneration += 1
      result(true)
      if service != nil {
        scheduleTeardownCheck()
      }
    case .getAdapterState:
      let service = ensureService()
      service.getAdapterState { [weak self] state in
        guard let self else { return }
        self.deliverOnMain {
          result(["state": state.rawValue])
        }
      }
    case let .startScan(timeoutMs, allowDuplicates):
      let service = ensureService()
      service.startScan(
        timeoutMs: timeoutMs,
        allowDuplicates: allowDuplicates
      ) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    case .stopScan:
      let service = ensureService()
      service.stopScan { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    case let .getSystemDevices(withServices):
      let service = ensureService()
      service.getSystemDevices(withServices: withServices) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain {
          switch outcome {
          case let .success(remoteIds):
            result(BleCentralService.systemDevicesPayload(remoteIds))
          case let .failure(error):
            result(Self.flutterError(error))
          }
        }
      }
    case let .connect(remoteId, timeoutMs):
      let service = ensureService()
      service.connect(remoteId: remoteId, timeoutMs: timeoutMs) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    case let .disconnect(remoteId):
      let service = ensureService()
      service.disconnect(remoteId: remoteId) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    case let .discoverServices(remoteId, timeoutMs):
      let service = ensureService()
      service.discoverServices(
        remoteId: remoteId,
        timeoutMs: timeoutMs
      ) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain {
          switch outcome {
          case let .success(discovered):
            result(discovered.dictionary)
          case let .failure(error):
            result(Self.flutterError(error))
          }
        }
      }
    case let .setNotifyValue(
      remoteId,
      serviceUuid,
      characteristicUuid,
      enable,
      timeoutMs
    ):
      let service = ensureService()
      service.setNotifyValue(
        remoteId: remoteId,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        enable: enable,
        timeoutMs: timeoutMs
      ) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    case let .writeCharacteristic(
      remoteId,
      serviceUuid,
      characteristicUuid,
      value,
      withoutResponse,
      timeoutMs
    ):
      let service = ensureService()
      service.writeCharacteristic(
        remoteId: remoteId,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        value: value,
        withoutResponse: withoutResponse,
        timeoutMs: timeoutMs
      ) { [weak self] outcome in
        guard let self else { return }
        self.deliverOnMain { Self.replyBool(result, outcome) }
      }
    }
  }

  private static func replyBool(
    _ result: @escaping FlutterResult,
    _ outcome: Result<Bool, BleCentralError>
  ) {
    switch outcome {
    case let .success(value):
      result(value)
    case let .failure(error):
      result(flutterError(error))
    }
  }

  private static func flutterError(_ error: BleCentralError) -> FlutterError {
    FlutterError(
      code: error.code,
      message: error.message,
      details: error.details
    )
  }

  // MARK: - Service lifecycle

  /// Creates the radio and service once; repeated calls reuse them until a
  /// teardown releases the service. Construction and wiring run synchronously
  /// on the BLE serial queue so the central manager is created there and every
  /// queue-confined radio/service state starts on that queue.
  private func ensureService() -> BleCentralService {
    if let service {
      return service
    }
    serviceToken += 1
    let token = serviceToken
    let timeoutScheduler = serviceTimeoutScheduler
    let created: BleCentralService = queue.sync {
      let radio = radioFactory(queue)
      return BleCentralService(
        queue: queue,
        radio: radio,
        onEvent: { [weak self] event in
          self?.deliverEvent(event, token: token)
        },
        onNotifications: { [weak self] notifications in
          self?.deliverNotifications(notifications, token: token)
        },
        notificationEpochProvider: { [weak self] in
          self?.notificationListenerEpochOnQueue()
        },
        timeoutScheduler: timeoutScheduler
      )
    }
    self.service = created
    return created
  }

  /// Updates the listener epoch from the main thread while serializing with
  /// the BLE queue. Returns the new epoch for the main-thread mirror.
  @discardableResult
  private func updateListenerOnQueue(attached: Bool) -> Int {
    queue.sync {
      listenerEpoch += 1
      listenerAttached = attached
      return listenerEpoch
    }
  }

  /// Must be called on the BLE queue (notification arrival and flush).
  private func notificationListenerEpochOnQueue() -> Int? {
    listenerAttached ? listenerEpoch : nil
  }

  private func cancelTeardownCheck() {
    teardownWorkItem?.cancel()
    teardownWorkItem = nil
  }

  private func scheduleTeardownCheck() {
    cancelTeardownCheck()
    let work = DispatchWorkItem { [weak self] in
      self?.teardownIfUnused()
    }
    teardownWorkItem = work
    teardownScheduler(work, Self.teardownDelay)
  }

  /// Runs one second after `unsubscribe` / EventChannel `onCancel`: shuts the
  /// service down only when neither a MethodChannel subscriber nor a
  /// notification listener remains.
  private func teardownIfUnused() {
    teardownWorkItem = nil
    guard !subscribed, notificationSink == nil else { return }
    guard let service else { return }
    self.service = nil
    serviceToken += 1
    pendingNotifications.removeAll()
    service.shutdown()
    NSLog("[BLE] channel teardown")
  }

  // MARK: - Events to Dart

  private func deliverEvent(_ event: BleCentralEvent, token: Int) {
    deliverOnMain { [weak self] in
      guard let self, self.serviceToken == token else { return }
      self.push(event)
    }
  }

  private func deliverReplay(
    _ events: [BleCentralEvent],
    token: Int,
    generation: Int
  ) {
    deliverOnMain { [weak self] in
      guard let self,
            self.serviceToken == token,
            self.subscribed,
            self.replayGeneration == generation
      else { return }
      for event in events {
        self.push(event)
      }
    }
  }

  private func push(_ event: BleCentralEvent) {
    guard let channel else { return }
    if case let .connectionStateChanged(remoteId, state, _, _) = event,
       state == .disconnected {
      discardPendingNotifications(forRemoteId: remoteId)
    }
    channel.invokeMethod(
      event.methodName,
      arguments: event.arguments { FlutterStandardTypedData(bytes: $0) }
    )
  }

  private func discardPendingNotifications(forRemoteId remoteId: String) {
    let key = BleUUID.normalizeRemoteId(remoteId) ?? remoteId
    pendingNotifications.removeAll { $0.remoteId == key }
    if pendingNotifications.isEmpty {
      pendingNotificationEpoch = nil
    }
  }

  // MARK: - Notification batching

  private func deliverNotifications(_ notifications: [BleNotification], token: Int) {
    guard !notifications.isEmpty else { return }
    // Runs on the BLE queue. Drop immediately when no EventChannel listener
    // is attached, and carry the epoch across the main hop so cancelling or
    // re-listening before delivery invalidates stale batches.
    guard let epoch = notificationListenerEpochOnQueue() else { return }
    deliverOnMain { [weak self] in
      guard let self,
            self.serviceToken == token,
            self.mainListenerEpoch == epoch,
            self.notificationSink != nil
      else { return }
      self.enqueueNotifications(notifications)
    }
  }

  /// On the main thread: drops the batch when nobody listens, otherwise keeps
  /// it and arranges at most one EventChannel message per main-thread turn.
  private func enqueueNotifications(_ notifications: [BleNotification]) {
    guard notificationSink != nil else { return }
    pendingNotifications.append(contentsOf: notifications)
    pendingNotificationEpoch = mainListenerEpoch
    guard !notificationFlushScheduled else { return }
    notificationFlushScheduled = true
    DispatchQueue.main.async { [weak self] in
      self?.flushNotifications()
    }
  }

  private func flushNotifications() {
    notificationFlushScheduled = false
    guard let sink = notificationSink,
          let epoch = pendingNotificationEpoch,
          epoch == mainListenerEpoch,
          !pendingNotifications.isEmpty
    else {
      pendingNotifications.removeAll()
      pendingNotificationEpoch = nil
      return
    }
    let batch = pendingNotifications
    pendingNotifications.removeAll(keepingCapacity: true)
    pendingNotificationEpoch = nil
    let entries: [[String: Any]] = batch.map { notification in
      notification.entry { FlutterStandardTypedData(bytes: $0) }
    }
    sink(entries)
  }

  // MARK: - Main-thread hop

  private func deliverOnMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
      block()
    } else {
      DispatchQueue.main.async(execute: block)
    }
  }

  // MARK: - Argument parsing

  private enum ParsedCall {
    case getAdapterState
    case subscribe
    case unsubscribe
    case startScan(timeoutMs: Int?, allowDuplicates: Bool)
    case stopScan
    case getSystemDevices(withServices: [String])
    case connect(remoteId: String, timeoutMs: Int)
    case disconnect(remoteId: String)
    case discoverServices(remoteId: String, timeoutMs: Int)
    case setNotifyValue(
      remoteId: String,
      serviceUuid: String,
      characteristicUuid: String,
      enable: Bool,
      timeoutMs: Int
    )
    case writeCharacteristic(
      remoteId: String,
      serviceUuid: String,
      characteristicUuid: String,
      value: Data,
      withoutResponse: Bool,
      timeoutMs: Int
    )
  }

  private enum ParseOutcome {
    case call(ParsedCall)
    case badArguments
    case notImplemented
  }

  /// Pure method/argument validation. Runs before the service exists, so
  /// unknown methods and malformed arguments never create a central manager.
  private static func parse(method: String, arguments: Any?) -> ParseOutcome {
    switch method {
    case "getAdapterState":
      return .call(.getAdapterState)
    case "subscribe":
      return .call(.subscribe)
    case "unsubscribe":
      return .call(.unsubscribe)
    case "stopScan":
      return .call(.stopScan)
    case "startScan":
      guard let dictionary = arguments as? [String: Any] else {
        return .badArguments
      }
      let timeoutRaw = dictionary["timeout_ms"]
      let timeoutMs: Int?
      if timeoutRaw == nil || timeoutRaw is NSNull {
        timeoutMs = nil
      } else if let parsed = intValue(timeoutRaw), parsed >= 0 {
        timeoutMs = parsed
      } else {
        return .badArguments
      }
      guard let allowDuplicates = boolValue(dictionary["allow_duplicates"]) else {
        return .badArguments
      }
      return .call(.startScan(
        timeoutMs: timeoutMs,
        allowDuplicates: allowDuplicates
      ))
    case "getSystemDevices":
      guard
        let dictionary = arguments as? [String: Any],
        let withServices = dictionary["with_services"] as? [String]
      else {
        return .badArguments
      }
      for raw in withServices where BleUUID.normalize(raw) == nil {
        return .badArguments
      }
      return .call(.getSystemDevices(withServices: withServices))
    case "connect":
      guard
        let dictionary = arguments as? [String: Any],
        let remoteId = dictionary["remote_id"] as? String,
        let timeoutMs = timeoutValue(dictionary)
      else {
        return .badArguments
      }
      // A malformed remote_id is a business error from the service
      // (`connect` / "invalid remoteId"), not bad_args.
      return .call(.connect(remoteId: remoteId, timeoutMs: timeoutMs))
    case "disconnect":
      guard
        let dictionary = arguments as? [String: Any],
        let remoteId = validRemoteId(dictionary["remote_id"])
      else {
        return .badArguments
      }
      return .call(.disconnect(remoteId: remoteId))
    case "discoverServices":
      guard
        let dictionary = arguments as? [String: Any],
        let remoteId = validRemoteId(dictionary["remote_id"]),
        let timeoutMs = timeoutValue(dictionary)
      else {
        return .badArguments
      }
      return .call(.discoverServices(remoteId: remoteId, timeoutMs: timeoutMs))
    case "setNotifyValue":
      guard
        let dictionary = arguments as? [String: Any],
        let remoteId = validRemoteId(dictionary["remote_id"]),
        let serviceUuid = validUuid(dictionary["service_uuid"]),
        let characteristicUuid = validUuid(dictionary["characteristic_uuid"]),
        let enable = boolValue(dictionary["enable"]),
        let timeoutMs = timeoutValue(dictionary)
      else {
        return .badArguments
      }
      return .call(.setNotifyValue(
        remoteId: remoteId,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        enable: enable,
        timeoutMs: timeoutMs
      ))
    case "writeCharacteristic":
      guard
        let dictionary = arguments as? [String: Any],
        let remoteId = validRemoteId(dictionary["remote_id"]),
        let serviceUuid = validUuid(dictionary["service_uuid"]),
        let characteristicUuid = validUuid(dictionary["characteristic_uuid"]),
        let value = dataValue(dictionary["value"]),
        let withoutResponse = boolValue(dictionary["without_response"]),
        let timeoutMs = timeoutValue(dictionary)
      else {
        return .badArguments
      }
      return .call(.writeCharacteristic(
        remoteId: remoteId,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        value: value,
        withoutResponse: withoutResponse,
        timeoutMs: timeoutMs
      ))
    default:
      return .notImplemented
    }
  }

  private static func timeoutValue(_ dictionary: [String: Any]) -> Int? {
    guard let value = intValue(dictionary["timeout_ms"]), value >= 0 else {
      return nil
    }
    return value
  }

  private static func validRemoteId(_ raw: Any?) -> String? {
    guard
      let value = raw as? String,
      BleUUID.normalizeRemoteId(value) != nil
    else { return nil }
    return value
  }

  private static func validUuid(_ raw: Any?) -> String? {
    guard
      let value = raw as? String,
      BleUUID.normalize(value) != nil
    else { return nil }
    return value
  }

  private static func dataValue(_ raw: Any?) -> Data? {
    if let typed = raw as? FlutterStandardTypedData {
      return typed.data
    }
    if let data = raw as? Data {
      return data
    }
    return nil
  }

  /// Flutter decodes `bool` as a CFBoolean-backed NSNumber. Rejecting every
  /// other number keeps a numeric field from flipping a boolean.
  private static func boolValue(_ raw: Any?) -> Bool? {
    guard let number = raw as? NSNumber else { return nil }
    guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
  }

  /// Accepts integer NSNumber values and rejects booleans and floats.
  private static func intValue(_ raw: Any?) -> Int? {
    guard let number = raw as? NSNumber else { return nil }
    guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let type = String(cString: number.objCType)
    guard type != "d", type != "f" else { return nil }
    return Int(number.int64Value)
  }
}
