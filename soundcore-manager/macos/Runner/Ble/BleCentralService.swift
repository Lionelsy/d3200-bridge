import Foundation

// MARK: - Results and phases

/// Result of a successful `discoverServices` call. `dictionary` is the exact
/// payload returned over the `soundcore/ble` method channel.
struct BleDiscoveredServices: Equatable {
  let remoteId: String
  let mtu: Int
  let services: [BleServiceInfo]

  var dictionary: [String: Any] {
    [
      "remote_id": remoteId,
      "mtu": mtu,
      "services": services.map { $0.dictionary },
    ]
  }
}

/// Lifecycle phase of one connection session. Confined to the BLE queue and
/// exposed only through diagnostics.
enum BleSessionPhase: String, Equatable {
  case connecting
  case connected
  case cancelling
}

/// Read-only diagnostic snapshot of the state machine, used by tests and
/// logging. Never carried over a channel.
struct BleCentralSnapshot: Equatable {
  let adapterState: BleAdapterState
  let isScanning: Bool
  let scanId: Int
  let sessionPhases: [String: BleSessionPhase]
  let sessionGenerations: [String: Int]
  let connectedRemoteIds: [String]
  let notifyingRefs: Set<BleCharacteristicRef>
  let pendingOperationCount: Int
  let isShutdown: Bool
}

// MARK: - BleCentralService

/// The BLE state machine behind `BleChannel` and the `soundcore/ble` channel.
///
/// Threading contract:
/// - Every piece of state lives on the dedicated serial `queue` passed to
///   `init(queue:radio:onEvent:onNotifications:)`. CoreBluetooth callbacks and
///   `radio` calls use the same queue. There are no locks.
/// - Public request methods may be called from any thread. When the caller is
///   already on `queue` the request runs inline; otherwise it is dispatched
///   asynchronously onto `queue`. Completion handlers, `onEvent` and
///   `onNotifications` are always invoked on `queue`, in FIFO order.
/// - `BleChannel` owns the hop to the main thread (`deliverOnMain`) for both
///   method replies and pushed events. This file never touches the main queue.
///
/// Handlers: pass `onEvent` / `onNotifications` to `init` (preferred, so an
/// early CoreBluetooth state callback restored by `CoreBluetoothRadio` cannot
/// race handler installation) or assign them before issuing any request.
///
/// Error contract for the method channel:
/// - Malformed arguments fail with `BleCentralError.invalidArguments`
///   (`code: "bad_args"`, `message: "invalid arguments"`). `connect` with a
///   malformed identifier fails with `code: "connect"`, `message: "invalid
///   remoteId"` as required by the protocol.
/// - Business errors use `code = <operation>` (`connect`, `disconnect`,
///   `discoverServices`, `setNotifyValue`, `writeCharacteristic`, `startScan`,
///   `getSystemDevices`). Timeouts carry a message containing `timeout`;
///   disconnects carry the exact message `device is disconnected`; adapter-off
///   failures carry `bluetooth must be turned on`.
///
/// Logging: only state transitions, error codes and MTU values are logged.
/// Characteristic values, writes and notifications are never logged.
final class BleCentralService: BleRadioEventSink {
  typealias EventHandler = (BleCentralEvent) -> Void
  typealias NotificationHandler = ([BleNotification]) -> Void
  typealias Completion<T> = (Result<T, BleCentralError>) -> Void
  /// Returns the current listener epoch, or nil when no listener is attached.
  typealias NotificationEpochProvider = () -> Int?
  typealias TimeoutScheduler = (DispatchWorkItem, Int) -> Void

  // MARK: Tunables

  /// Maximum number of peripherals tracked by the per-scan dedup table.
  static let scanDedupCapacity = 2048
  /// Minimum interval between RSSI-only scan result refreshes for one peer.
  static let scanRSSIRefreshNanos: UInt64 = 250_000_000
  /// Bounded settle timeout while a session is in `.cancelling`. If the radio
  /// never delivers `didDisconnectPeripheral` for a cancelled pending connect,
  /// the session still settles to `.disconnected` cleanly instead of wedging.
  static let cancelSettleTimeoutMs = 1_500

  // MARK: Dependencies and handlers

  let queue: DispatchQueue
  private let radio: BleRadio
  private let queueKey = DispatchSpecificKey<UInt8>()

  /// Native-to-Dart pushes on `soundcore/ble`. Invoked on `queue`.
  var onEvent: EventHandler?
  /// Batched notification entries for `soundcore/ble/notifications`. Invoked on
  /// `queue`; entries preserve arrival order and per-notification boundaries,
  /// and values are never concatenated. The channel drops batches when there
  /// is no EventChannel listener.
  var onNotifications: NotificationHandler?

  /// Monotonic clock used for scan rate limiting. Replaceable in tests before
  /// the scan starts; defaults to `DispatchTime.now().uptimeNanoseconds`.
  var scanClock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

  /// Optional notification listener gate. When set, it is queried on `queue`
  /// at the moment a notification arrives; a nil epoch means no listener is
  /// attached and the notification is dropped immediately. Each queued
  /// notification carries its arrival epoch so a listener change before the
  /// batch flushes also drops stale entries.
  var notificationEpochProvider: NotificationEpochProvider?

  /// Schedules one-shot timeout work items. Defaults to `queue.asyncAfter`;
  /// tests can supply a manual scheduler so timeout behaviour is driven
  /// deterministically without wall-clock waits.
  var timeoutScheduler: TimeoutScheduler

  // MARK: Queue-confined state (read/write only on `queue`)

  private(set) var adapterState: BleAdapterState
  private(set) var isScanning = false
  private(set) var scanId = 0
  private(set) var notifyingRefs: Set<BleCharacteristicRef> = []
  private(set) var isShutdown = false

  private struct Session {
    let remoteId: String
    let generation: Int
    var phase: BleSessionPhase
    var services: [BleServiceInfo]
    var connectTimeout: DispatchWorkItem?
    var cancelTimeout: DispatchWorkItem?
  }

  private struct ScanSignature: Equatable {
    let advName: String?
    let connectable: Bool
    let manufacturerData: Data?
    let serviceUuids: [String]
    let serviceData: [String: Data]

    init(_ advertisement: BleAdvertisement) {
      self.advName = advertisement.advName
      self.connectable = advertisement.connectable
      self.manufacturerData = advertisement.manufacturerData
      self.serviceUuids = advertisement.serviceUuids
      self.serviceData = advertisement.serviceData
    }
  }

  private struct ScanDedupEntry {
    var signature: ScanSignature
    var lastForwardedAt: UInt64
  }

  private final class PendingDiscovery {
    let id: Int
    let remoteId: String
    let generation: Int
    let completion: Completion<BleDiscoveredServices>
    var timeout: DispatchWorkItem?

    init(
      id: Int,
      remoteId: String,
      generation: Int,
      completion: @escaping Completion<BleDiscoveredServices>
    ) {
      self.id = id
      self.remoteId = remoteId
      self.generation = generation
      self.completion = completion
    }
  }

  private final class PendingSetNotify {
    let id: Int
    let ref: BleCharacteristicRef
    let enable: Bool
    let generation: Int
    let supersededPrevious: Bool
    let completion: Completion<Bool>
    var timeout: DispatchWorkItem?

    init(
      id: Int,
      ref: BleCharacteristicRef,
      enable: Bool,
      generation: Int,
      supersededPrevious: Bool,
      completion: @escaping Completion<Bool>
    ) {
      self.id = id
      self.ref = ref
      self.enable = enable
      self.generation = generation
      self.supersededPrevious = supersededPrevious
      self.completion = completion
    }
  }

  private final class PendingWrite {
    let id: Int
    let ref: BleCharacteristicRef
    let withoutResponse: Bool
    var bytes: Data?
    let generation: Int
    let completion: Completion<Bool>
    var timeout: DispatchWorkItem?

    init(
      id: Int,
      ref: BleCharacteristicRef,
      withoutResponse: Bool,
      bytes: Data?,
      generation: Int,
      completion: @escaping Completion<Bool>
    ) {
      self.id = id
      self.ref = ref
      self.withoutResponse = withoutResponse
      self.bytes = bytes
      self.generation = generation
      self.completion = completion
    }
  }

  private var sessions: [String: Session] = [:]
  /// Peers whose session already ended. A `didConnect` without a live session
  /// is treated as a CoreBluetooth state restoration only when its identifier
  /// has never been retired; a late callback for a finished session is dropped.
  private var retiredRemoteIds: Set<String> = []
  private var generationCounter = 0
  private var pendingSequence = 0

  private var scanDedup: [String: ScanDedupEntry] = [:]
  private var scanDedupOrder: [String] = []
  private var scanTimeoutWorkItem: DispatchWorkItem?

  private var pendingDiscoveries: [String: PendingDiscovery] = [:]
  private var pendingSetNotifies: [BleCharacteristicRef: PendingSetNotify] = [:]
  /// Characteristics whose previous `setNotifyValue` timed out, so an in-flight
  /// stale transition callback may still arrive ahead of a retry's callback.
  private var staleSetNotifyRefs: Set<BleCharacteristicRef> = []
  private var pendingWithResponseWrites: [PendingWrite] = []
  private var pendingWithoutResponseWrites: [PendingWrite] = []

  private var pendingNotifications: [PendingNotification] = []
  private var notificationFlushScheduled = false

  private struct PendingNotification {
    let epoch: Int?
    let notification: BleNotification
  }

  // MARK: - Init

  init(
    queue: DispatchQueue,
    radio: BleRadio,
    onEvent: EventHandler? = nil,
    onNotifications: NotificationHandler? = nil,
    notificationEpochProvider: NotificationEpochProvider? = nil,
    timeoutScheduler: TimeoutScheduler? = nil
  ) {
    self.queue = queue
    self.radio = radio
    self.onEvent = onEvent
    self.onNotifications = onNotifications
    self.notificationEpochProvider = notificationEpochProvider
    self.adapterState = radio.state
    self.timeoutScheduler = timeoutScheduler ?? { work, milliseconds in
      queue.asyncAfter(
        deadline: .now() + .milliseconds(milliseconds),
        execute: work
      )
    }
    queue.setSpecific(key: queueKey, value: 1)
    radio.eventSink = self
  }

  // MARK: - Queue helpers

  private func onQueue(_ work: @escaping () -> Void) {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      work()
    } else {
      queue.async(execute: work)
    }
  }

  private func emit(_ event: BleCentralEvent) {
    onEvent?(event)
  }

  private func nextPendingId() -> Int {
    pendingSequence += 1
    return pendingSequence
  }

  /// Schedules a one-shot timeout on the BLE queue. Must be called on `queue`.
  private func scheduleTimeout(
    milliseconds: Int,
    _ handler: @escaping (BleCentralService) -> Void
  ) -> DispatchWorkItem {
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      handler(self)
    }
    timeoutScheduler(work, milliseconds)
    return work
  }

  private func rejectIfShutdown<T>(
    _ operation: String,
    _ completion: Completion<T>
  ) -> Bool {
    guard isShutdown else { return false }
    completion(.failure(.disconnected(operation: operation)))
    return true
  }

  // MARK: - Adapter state, replay and lifecycle

  func getAdapterState(completion: @escaping (BleAdapterState) -> Void) {
    onQueue { completion(self.adapterState) }
  }

  /// Events to push to Dart after the `subscribe` reply: current adapter
  /// state, then `connected` for every live connected session (including
  /// restored connections), then the active scan state when scanning.
  func subscriptionReplayEvents(
    completion: @escaping ([BleCentralEvent]) -> Void
  ) {
    onQueue {
      var events: [BleCentralEvent] = [.adapterStateChanged(self.adapterState)]
      let connectedIds = self.sessions
        .filter { $0.value.phase == .connected }
        .map { $0.key }
        .sorted()
      for id in connectedIds {
        events.append(.connected(remoteId: id))
      }
      if self.isScanning {
        events.append(.scanStateChanged(isScanning: true, scanId: self.scanId))
      }
      completion(events)
    }
  }

  /// Stops scanning, disconnects every session, fails every pending request
  /// and detaches from the radio. Idempotent. The service is terminal after
  /// shutdown; `BleChannel` creates a fresh radio and service on the next
  /// legal call.
  func shutdown() {
    onQueue { self.performShutdown() }
  }

  private func performShutdown() {
    guard !isShutdown else { return }
    isShutdown = true

    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    if isScanning {
      isScanning = false
      clearScanDedup()
      radio.stopScan()
      emit(.scanStateChanged(isScanning: false, scanId: scanId))
    } else {
      clearScanDedup()
    }

    let ids = sessions.keys.sorted()
    for id in ids {
      cleanupSession(
        remoteId: id,
        retire: true,
        cancelOnRadio: true,
        emitDisconnected: true
      )
    }
    failAllPending()
    notifyingRefs.removeAll()
    pendingNotifications.removeAll()
    notificationFlushScheduled = false
    radio.eventSink = nil
    NSLog("[BLE] service shutdown")
  }

  // MARK: - Diagnostics

  /// Synchronous snapshot for tests. Calls made from outside the service queue
  /// block on `queue.sync`; the service never blocks waiting on another queue.
  func debugSnapshot() -> BleCentralSnapshot {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return makeSnapshot()
    }
    return queue.sync { makeSnapshot() }
  }

  func debugSnapshot(completion: @escaping (BleCentralSnapshot) -> Void) {
    onQueue { completion(self.makeSnapshot()) }
  }

  private func makeSnapshot() -> BleCentralSnapshot {
    var phases: [String: BleSessionPhase] = [:]
    var generations: [String: Int] = [:]
    for (id, session) in sessions {
      phases[id] = session.phase
      generations[id] = session.generation
    }
    let connectedIds = phases
      .filter { $0.value == .connected }
      .map { $0.key }
      .sorted()
    let pendingCount = pendingDiscoveries.count
      + pendingSetNotifies.count
      + pendingWithResponseWrites.count
      + pendingWithoutResponseWrites.count
    return BleCentralSnapshot(
      adapterState: adapterState,
      isScanning: isScanning,
      scanId: scanId,
      sessionPhases: phases,
      sessionGenerations: generations,
      connectedRemoteIds: connectedIds,
      notifyingRefs: notifyingRefs,
      pendingOperationCount: pendingCount,
      isShutdown: isShutdown
    )
  }

  // MARK: - Scanning

  func startScan(
    timeoutMs: Int?,
    allowDuplicates: Bool,
    completion: @escaping Completion<Bool>
  ) {
    onQueue {
      if self.rejectIfShutdown("startScan", completion) { return }
      if let timeoutMs, timeoutMs < 0 {
        completion(.failure(.invalidArguments))
        return
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "startScan")))
        return
      }
      self.scanTimeoutWorkItem?.cancel()
      self.scanTimeoutWorkItem = nil
      self.scanId += 1
      let id = self.scanId
      self.isScanning = true
      self.clearScanDedup()
      // Emit the new round before starting the radio so a discovery delivered
      // synchronously by a radio implementation always follows the round
      // marker, and Dart receives the marker before the method reply.
      self.emit(.scanStateChanged(isScanning: true, scanId: id))
      NSLog("[BLE] scan start id=\(id)")
      self.radio.startScan(allowDuplicates: allowDuplicates)
      if let timeoutMs {
        self.scanTimeoutWorkItem = self.scheduleTimeout(milliseconds: timeoutMs) {
          service in
          service.handleScanTimeout(scanId: id)
        }
      }
      completion(.success(true))
    }
  }

  func stopScan(completion: @escaping Completion<Bool>) {
    onQueue {
      self.scanTimeoutWorkItem?.cancel()
      self.scanTimeoutWorkItem = nil
      if self.isScanning {
        self.isScanning = false
        self.clearScanDedup()
        self.radio.stopScan()
        let id = self.scanId
        self.emit(.scanStateChanged(isScanning: false, scanId: id))
        NSLog("[BLE] scan stop id=\(id)")
      }
      completion(.success(true))
    }
  }

  private func handleScanTimeout(scanId id: Int) {
    guard !isShutdown, isScanning, scanId == id else { return }
    scanTimeoutWorkItem = nil
    isScanning = false
    clearScanDedup()
    radio.stopScan()
    emit(.scanStateChanged(isScanning: false, scanId: id))
    NSLog("[BLE] scan stop id=\(id)")
  }

  private func clearScanDedup() {
    scanDedup.removeAll(keepingCapacity: true)
    scanDedupOrder.removeAll(keepingCapacity: true)
  }

  // MARK: - System devices

  func getSystemDevices(
    withServices: [String],
    completion: @escaping Completion<[String]>
  ) {
    onQueue {
      if self.rejectIfShutdown("getSystemDevices", completion) { return }
      var normalized: [String] = []
      normalized.reserveCapacity(withServices.count)
      for raw in withServices {
        guard let uuid = BleUUID.normalize(raw) else {
          completion(.failure(.invalidArguments))
          return
        }
        normalized.append(uuid)
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "getSystemDevices")))
        return
      }
      var seen = Set<String>()
      var remoteIds: [String] = []
      for uuid in normalized {
        for rawId in self.radio.systemConnectedRemoteIds(serviceUuid: uuid) {
          let canonical = BleUUID.normalizeRemoteId(rawId) ?? rawId
          if seen.insert(canonical).inserted {
            remoteIds.append(canonical)
          }
        }
      }
      completion(.success(remoteIds))
    }
  }

  /// `{devices: [{remote_id}]}` payload for `getSystemDevices`. System devices
  /// carry no platform name in this protocol.
  static func systemDevicesPayload(_ remoteIds: [String]) -> [String: Any] {
    let devices: [[String: Any]] = remoteIds.map { ["remote_id": $0] }
    return ["devices": devices]
  }

  // MARK: - Connection

  func connect(
    remoteId: String,
    timeoutMs: Int,
    completion: @escaping Completion<Bool>
  ) {
    onQueue {
      if self.rejectIfShutdown("connect", completion) { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else {
        completion(.failure(BleCentralError(
          code: "connect",
          message: "invalid remoteId",
          details: remoteId
        )))
        return
      }
      guard timeoutMs >= 0 else {
        completion(.failure(.invalidArguments))
        return
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "connect", remoteId: canonicalId)))
        return
      }
      if let existing = self.sessions[canonicalId] {
        switch existing.phase {
        case .connected, .connecting:
          // Idempotent while a connection is live or already in flight.
          completion(.success(true))
          return
        case .cancelling:
          // A cancel is still in flight. Replace the dying session with a
          // fresh attempt (new generation/attempt token); late callbacks for
          // the old attempt no longer match this session and are ignored.
          if var dying = self.sessions.removeValue(forKey: canonicalId) {
            dying.connectTimeout?.cancel()
            dying.connectTimeout = nil
            dying.cancelTimeout?.cancel()
            dying.cancelTimeout = nil
          }
          self.removeNotifyingRefs(for: canonicalId)
          self.discardPendingNotifications(for: canonicalId)
          self.failPending(for: canonicalId)
        }
      }

      self.generationCounter += 1
      let generation = self.generationCounter
      self.sessions[canonicalId] = Session(
        remoteId: canonicalId,
        generation: generation,
        phase: .connecting,
        services: [],
        connectTimeout: nil,
        cancelTimeout: nil
      )
      // Register the session before asking the radio: a synchronous callback
      // from a fake radio sees the connecting session instead of a stray peer.
      let started = self.radio.connect(
        remoteId: canonicalId,
        attempt: generation
      )
      guard started else {
        self.sessions.removeValue(forKey: canonicalId)
        // No peripheral exists for this identifier; ignore any stray callback.
        self.retiredRemoteIds.insert(canonicalId)
        completion(.failure(BleCentralError(
          code: "connect",
          message: "Peripheral not found",
          details: canonicalId
        )))
        return
      }
      self.retiredRemoteIds.remove(canonicalId)
      if let session = self.sessions[canonicalId],
         session.generation == generation,
         session.phase == .connecting {
        let work = self.scheduleTimeout(milliseconds: timeoutMs) { service in
          service.handleConnectTimeout(
            remoteId: canonicalId,
            generation: generation
          )
        }
        self.sessions[canonicalId]?.connectTimeout = work
      }
      completion(.success(true))
    }
  }

  func disconnect(
    remoteId: String,
    completion: @escaping Completion<Bool>
  ) {
    onQueue {
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else {
        completion(.failure(.invalidArguments))
        return
      }
      guard !self.isShutdown else {
        completion(.success(true))
        return
      }
      if var session = self.sessions[canonicalId] {
        switch session.phase {
        case .connecting, .connected:
          session.connectTimeout?.cancel()
          session.connectTimeout = nil
          session.cancelTimeout?.cancel()
          session.phase = .cancelling
          session.services = []
          let generation = session.generation
          session.cancelTimeout = self.scheduleTimeout(
            milliseconds: Self.cancelSettleTimeoutMs
          ) { service in
            service.handleCancelSettleTimeout(
              remoteId: canonicalId,
              generation: generation
            )
          }
          self.sessions[canonicalId] = session
          self.removeNotifyingRefs(for: canonicalId)
          self.discardPendingNotifications(for: canonicalId)
          self.failPending(for: canonicalId)
          self.radio.cancelConnection(remoteId: canonicalId)
        case .cancelling:
          // Already cancelling; the radio callback (or cancel settle timer)
          // will publish disconnected.
          break
        }
      }
      completion(.success(true))
    }
  }

  private func handleConnectTimeout(remoteId: String, generation: Int) {
    guard !isShutdown,
          let session = sessions[remoteId],
          session.generation == generation,
          session.phase == .connecting
    else { return }
    if var updated = sessions[remoteId] {
      updated.connectTimeout = nil
      updated.cancelTimeout?.cancel()
      updated.phase = .cancelling
      updated.cancelTimeout = scheduleTimeout(
        milliseconds: Self.cancelSettleTimeoutMs
      ) { service in
        service.handleCancelSettleTimeout(
          remoteId: remoteId,
          generation: generation
        )
      }
      sessions[remoteId] = updated
    }
    radio.cancelConnection(remoteId: remoteId)
    NSLog("[BLE] connect timeout id=\(remoteId)")
  }

  private func handleCancelSettleTimeout(remoteId: String, generation: Int) {
    guard !isShutdown,
          let session = sessions[remoteId],
          session.generation == generation,
          session.phase == .cancelling
    else { return }
    NSLog("[BLE] cancel settle timeout id=\(remoteId)")
    cleanupSession(
      remoteId: remoteId,
      retire: true,
      cancelOnRadio: false,
      emitDisconnected: true
    )
  }

  // MARK: - GATT discovery

  func discoverServices(
    remoteId: String,
    timeoutMs: Int,
    completion: @escaping Completion<BleDiscoveredServices>
  ) {
    onQueue {
      if self.rejectIfShutdown("discoverServices", completion) { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId),
            timeoutMs >= 0
      else {
        completion(.failure(.invalidArguments))
        return
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "discoverServices", remoteId: canonicalId)))
        return
      }
      guard let session = self.sessions[canonicalId], session.phase == .connected else {
        completion(.failure(.disconnected(operation: "discoverServices", remoteId: canonicalId)))
        return
      }
      if let previous = self.pendingDiscoveries.removeValue(forKey: canonicalId) {
        previous.timeout?.cancel()
        previous.completion(.failure(BleCentralError(
          code: "discoverServices",
          message: "service discovery superseded",
          details: canonicalId
        )))
      }
      guard let current = self.sessions[canonicalId], current.phase == .connected else {
        completion(.failure(.disconnected(operation: "discoverServices", remoteId: canonicalId)))
        return
      }
      let pending = PendingDiscovery(
        id: self.nextPendingId(),
        remoteId: canonicalId,
        generation: current.generation,
        completion: completion
      )
      self.pendingDiscoveries[canonicalId] = pending
      pending.timeout = self.scheduleTimeout(milliseconds: timeoutMs) { service in
        service.handleDiscoveryTimeout(
          remoteId: canonicalId,
          pendingId: pending.id
        )
      }
      self.radio.discoverServices(remoteId: canonicalId)
    }
  }

  private func handleDiscoveryTimeout(remoteId: String, pendingId: Int) {
    guard !isShutdown,
          let pending = pendingDiscoveries[remoteId],
          pending.id == pendingId
    else { return }
    pendingDiscoveries.removeValue(forKey: remoteId)
    pending.timeout?.cancel()
    pending.completion(.failure(.timeout(
      operation: "discoverServices",
      remoteId: remoteId
    )))
  }

  // MARK: - Notifications

  func setNotifyValue(
    remoteId: String,
    serviceUuid: String,
    characteristicUuid: String,
    enable: Bool,
    timeoutMs: Int,
    completion: @escaping Completion<Bool>
  ) {
    onQueue {
      if self.rejectIfShutdown("setNotifyValue", completion) { return }
      guard
        let canonicalId = BleUUID.normalizeRemoteId(remoteId),
        let normalizedService = BleUUID.normalize(serviceUuid),
        let normalizedCharacteristic = BleUUID.normalize(characteristicUuid),
        timeoutMs >= 0
      else {
        completion(.failure(.invalidArguments))
        return
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "setNotifyValue", remoteId: canonicalId)))
        return
      }
      guard let session = self.sessions[canonicalId], session.phase == .connected else {
        completion(.failure(.disconnected(operation: "setNotifyValue", remoteId: canonicalId)))
        return
      }
      let ref = BleCharacteristicRef(
        remoteId: canonicalId,
        serviceUuid: normalizedService,
        characteristicUuid: normalizedCharacteristic
      )
      guard let characteristic = self.characteristic(in: session, matching: ref) else {
        completion(.failure(BleCentralError(
          code: "setNotifyValue",
          message: "characteristic not found",
          details: canonicalId
        )))
        return
      }
      if enable && !(characteristic.properties.notify || characteristic.properties.indicate) {
        completion(.failure(BleCentralError(
          code: "setNotifyValue",
          message: "characteristic does not support notify or indicate",
          details: canonicalId
        )))
        return
      }
      var supersededPrevious = self.staleSetNotifyRefs.remove(ref) != nil
      if let previous = self.pendingSetNotifies.removeValue(forKey: ref) {
        supersededPrevious = true
        previous.timeout?.cancel()
        previous.completion(.failure(BleCentralError(
          code: "setNotifyValue",
          message: "setNotifyValue superseded",
          details: canonicalId
        )))
      }
      guard let current = self.sessions[canonicalId], current.phase == .connected else {
        completion(.failure(.disconnected(operation: "setNotifyValue", remoteId: canonicalId)))
        return
      }
      let pending = PendingSetNotify(
        id: self.nextPendingId(),
        ref: ref,
        enable: enable,
        generation: current.generation,
        supersededPrevious: supersededPrevious,
        completion: completion
      )
      self.pendingSetNotifies[ref] = pending
      pending.timeout = self.scheduleTimeout(milliseconds: timeoutMs) { service in
        service.handleSetNotifyTimeout(ref: ref, pendingId: pending.id)
      }
      self.radio.setNotify(ref, enabled: enable)
    }
  }

  private func handleSetNotifyTimeout(ref: BleCharacteristicRef, pendingId: Int) {
    guard !isShutdown,
          let pending = pendingSetNotifies[ref],
          pending.id == pendingId
    else { return }
    pendingSetNotifies.removeValue(forKey: ref)
    staleSetNotifyRefs.insert(ref)
    pending.timeout?.cancel()
    pending.completion(.failure(.timeout(
      operation: "setNotifyValue",
      remoteId: ref.remoteId
    )))
  }

  private func enqueueNotification(
    _ notification: BleNotification,
    epoch: Int?
  ) {
    pendingNotifications.append(PendingNotification(
      epoch: epoch,
      notification: notification
    ))
    guard !notificationFlushScheduled else { return }
    notificationFlushScheduled = true
    queue.async { [weak self] in
      self?.flushNotifications()
    }
  }

  private func flushNotifications() {
    notificationFlushScheduled = false
    guard !isShutdown else {
      pendingNotifications.removeAll()
      return
    }
    guard !pendingNotifications.isEmpty else { return }
    let batch: [BleNotification]
    if let provider = notificationEpochProvider {
      guard let currentEpoch = provider() else {
        pendingNotifications.removeAll(keepingCapacity: true)
        return
      }
      batch = pendingNotifications.compactMap { pending in
        pending.epoch == currentEpoch ? pending.notification : nil
      }
    } else {
      batch = pendingNotifications.map { $0.notification }
    }
    pendingNotifications.removeAll(keepingCapacity: true)
    guard !batch.isEmpty else { return }
    onNotifications?(batch)
  }

  // MARK: - Writes

  func writeCharacteristic(
    remoteId: String,
    serviceUuid: String,
    characteristicUuid: String,
    value: Data,
    withoutResponse: Bool,
    timeoutMs: Int,
    completion: @escaping Completion<Bool>
  ) {
    onQueue {
      if self.rejectIfShutdown("writeCharacteristic", completion) { return }
      guard
        let canonicalId = BleUUID.normalizeRemoteId(remoteId),
        let normalizedService = BleUUID.normalize(serviceUuid),
        let normalizedCharacteristic = BleUUID.normalize(characteristicUuid),
        timeoutMs >= 0
      else {
        completion(.failure(.invalidArguments))
        return
      }
      guard self.adapterState == .on else {
        completion(.failure(.bluetoothOff(operation: "writeCharacteristic", remoteId: canonicalId)))
        return
      }
      guard let session = self.sessions[canonicalId], session.phase == .connected else {
        completion(.failure(.disconnected(operation: "writeCharacteristic", remoteId: canonicalId)))
        return
      }
      let ref = BleCharacteristicRef(
        remoteId: canonicalId,
        serviceUuid: normalizedService,
        characteristicUuid: normalizedCharacteristic
      )
      guard let characteristic = self.characteristic(in: session, matching: ref) else {
        completion(.failure(BleCentralError(
          code: "writeCharacteristic",
          message: "characteristic not found",
          details: canonicalId
        )))
        return
      }
      if withoutResponse {
        guard characteristic.properties.writeWithoutResponse else {
          completion(.failure(BleCentralError(
            code: "writeCharacteristic",
            message: "characteristic does not support write without response",
            details: canonicalId
          )))
          return
        }
      } else {
        guard characteristic.properties.write else {
          completion(.failure(BleCentralError(
            code: "writeCharacteristic",
            message: "characteristic does not support write",
            details: canonicalId
          )))
          return
        }
      }
      let maxLength = self.radio.maximumWriteLength(
        remoteId: canonicalId,
        withoutResponse: withoutResponse
      )
      if maxLength <= 0 {
        completion(.failure(.disconnected(
          operation: "writeCharacteristic",
          remoteId: canonicalId
        )))
        return
      }
      if value.count > maxLength {
        let kind = withoutResponse ? "withoutResponse" : "withResponse"
        completion(.failure(BleCentralError(
          code: "writeCharacteristic",
          message: "write payload too large: \(value.count) bytes exceeds \(maxLength) bytes (\(kind))",
          details: canonicalId
        )))
        return
      }

      if withoutResponse {
        let hasQueuedWithoutResponse = self.pendingWithoutResponseWrites.contains {
          $0.ref.remoteId == canonicalId && $0.generation == session.generation
        }
        if !hasQueuedWithoutResponse
            && self.radio.canSendWriteWithoutResponse(remoteId: canonicalId) {
          self.radio.write(ref, value: value, withoutResponse: true)
          completion(.success(true))
          return
        }
        // No transmit credit yet, or earlier writes are still queued: wait for
        // peripheralIsReady so FIFO ordering is preserved.
        let pending = PendingWrite(
          id: self.nextPendingId(),
          ref: ref,
          withoutResponse: true,
          bytes: value,
          generation: session.generation,
          completion: completion
        )
        self.pendingWithoutResponseWrites.append(pending)
        pending.timeout = self.scheduleTimeout(milliseconds: timeoutMs) { service in
          service.handleWithoutResponseWriteTimeout(pendingId: pending.id)
        }
        return
      }

      // With response: wait for didWriteValueFor before answering.
      let pending = PendingWrite(
        id: self.nextPendingId(),
        ref: ref,
        withoutResponse: false,
        bytes: nil,
        generation: session.generation,
        completion: completion
      )
      self.pendingWithResponseWrites.append(pending)
      pending.timeout = self.scheduleTimeout(milliseconds: timeoutMs) { service in
        service.handleWithResponseWriteTimeout(ref: ref, pendingId: pending.id)
      }
      self.radio.write(ref, value: value, withoutResponse: false)
    }
  }

  private func handleWithResponseWriteTimeout(
    ref: BleCharacteristicRef,
    pendingId: Int
  ) {
    guard !isShutdown,
          let index = pendingWithResponseWrites.firstIndex(where: { $0.id == pendingId })
    else { return }
    let pending = pendingWithResponseWrites.remove(at: index)
    pending.timeout?.cancel()
    pending.completion(.failure(.timeout(
      operation: "writeCharacteristic",
      remoteId: pending.ref.remoteId
    )))
  }

  private func handleWithoutResponseWriteTimeout(pendingId: Int) {
    guard !isShutdown,
          let index = pendingWithoutResponseWrites.firstIndex(where: { $0.id == pendingId })
    else { return }
    let pending = pendingWithoutResponseWrites.remove(at: index)
    pending.timeout?.cancel()
    pending.bytes = nil
    pending.completion(.failure(.timeout(
      operation: "writeCharacteristic",
      remoteId: pending.ref.remoteId
    )))
  }

  // MARK: - Session cleanup helpers

  private func characteristic(
    in session: Session,
    matching ref: BleCharacteristicRef
  ) -> BleCharacteristicInfo? {
    guard let service = session.services.first(where: { $0.uuid == ref.serviceUuid })
    else { return nil }
    return service.characteristics.first(where: { $0.uuid == ref.characteristicUuid })
  }

  private func removeNotifyingRefs(for remoteId: String) {
    notifyingRefs = Set(notifyingRefs.filter { $0.remoteId != remoteId })
    staleSetNotifyRefs = Set(staleSetNotifyRefs.filter { $0.remoteId != remoteId })
  }

  private func discardPendingNotifications(for remoteId: String) {
    pendingNotifications.removeAll { $0.notification.remoteId == remoteId }
  }

  private func failPending(for remoteId: String) {
    if let pending = pendingDiscoveries.removeValue(forKey: remoteId) {
      pending.timeout?.cancel()
      pending.completion(.failure(.disconnected(
        operation: "discoverServices",
        remoteId: remoteId
      )))
    }
    let notifyRefs = pendingSetNotifies.keys.filter { $0.remoteId == remoteId }
    for ref in notifyRefs {
      guard let pending = pendingSetNotifies.removeValue(forKey: ref) else { continue }
      pending.timeout?.cancel()
      pending.completion(.failure(.disconnected(
        operation: "setNotifyValue",
        remoteId: remoteId
      )))
    }
    let withResponse = pendingWithResponseWrites.filter { $0.ref.remoteId == remoteId }
    if !withResponse.isEmpty {
      pendingWithResponseWrites.removeAll { $0.ref.remoteId == remoteId }
      for pending in withResponse {
        pending.timeout?.cancel()
        pending.completion(.failure(.disconnected(
          operation: "writeCharacteristic",
          remoteId: remoteId
        )))
      }
    }
    let withoutResponse = pendingWithoutResponseWrites.filter {
      $0.ref.remoteId == remoteId
    }
    if !withoutResponse.isEmpty {
      pendingWithoutResponseWrites.removeAll { $0.ref.remoteId == remoteId }
      for pending in withoutResponse {
        pending.timeout?.cancel()
        pending.bytes = nil
        pending.completion(.failure(.disconnected(
          operation: "writeCharacteristic",
          remoteId: remoteId
        )))
      }
    }
  }

  private func failAllPending() {
    let discoveries = Array(pendingDiscoveries.values)
    pendingDiscoveries.removeAll()
    for pending in discoveries {
      pending.timeout?.cancel()
      pending.completion(.failure(.disconnected(
        operation: "discoverServices",
        remoteId: pending.remoteId
      )))
    }
    let notifies = Array(pendingSetNotifies.values)
    pendingSetNotifies.removeAll()
    for pending in notifies {
      pending.timeout?.cancel()
      pending.completion(.failure(.disconnected(
        operation: "setNotifyValue",
        remoteId: pending.ref.remoteId
      )))
    }
    let withResponse = pendingWithResponseWrites
    pendingWithResponseWrites.removeAll()
    for pending in withResponse {
      pending.timeout?.cancel()
      pending.completion(.failure(.disconnected(
        operation: "writeCharacteristic",
        remoteId: pending.ref.remoteId
      )))
    }
    let withoutResponse = pendingWithoutResponseWrites
    pendingWithoutResponseWrites.removeAll()
    for pending in withoutResponse {
      pending.timeout?.cancel()
      pending.bytes = nil
      pending.completion(.failure(.disconnected(
        operation: "writeCharacteristic",
        remoteId: pending.ref.remoteId
      )))
    }
  }

  /// Removes the session, cancels its timeout, clears GATT/notify state and
  /// fails every pending request for the peer. Optionally tells the radio to
  /// cancel the connection and/or emits the disconnected event.
  private func cleanupSession(
    remoteId: String,
    retire: Bool,
    cancelOnRadio: Bool,
    emitDisconnected: Bool,
    disconnectCode: Int? = nil,
    disconnectDescription: String? = nil
  ) {
    guard let session = sessions.removeValue(forKey: remoteId) else { return }
    session.connectTimeout?.cancel()
    session.cancelTimeout?.cancel()
    if retire {
      retiredRemoteIds.insert(remoteId)
    }
    if cancelOnRadio {
      radio.cancelConnection(remoteId: remoteId)
    }
    removeNotifyingRefs(for: remoteId)
    discardPendingNotifications(for: remoteId)
    failPending(for: remoteId)
    if emitDisconnected {
      emit(.disconnected(
        remoteId: remoteId,
        code: disconnectCode,
        description: disconnectDescription
      ))
    }
  }

  // MARK: - BleRadioEventSink

  func radioDidUpdateState(_ state: BleAdapterState) {
    onQueue {
      guard !self.isShutdown else { return }
      self.adapterState = state
      guard state != .on else {
        self.emit(.adapterStateChanged(state))
        return
      }
      // Any non-poweredOn state stops the scan, tears down every session, fails
      // every pending request, and only then reports the adapter state.
      self.scanTimeoutWorkItem?.cancel()
      self.scanTimeoutWorkItem = nil
      if self.isScanning {
        self.isScanning = false
        self.clearScanDedup()
        self.radio.stopScan()
        self.emit(.scanStateChanged(isScanning: false, scanId: self.scanId))
        NSLog("[BLE] scan stop id=\(self.scanId)")
      } else {
        self.clearScanDedup()
      }
      let ids = self.sessions.keys.sorted()
      for id in ids {
        self.cleanupSession(
          remoteId: id,
          retire: true,
          cancelOnRadio: true,
          emitDisconnected: true
        )
      }
      self.failAllPending()
      self.notifyingRefs.removeAll()
      self.staleSetNotifyRefs.removeAll()
      self.pendingNotifications.removeAll()
      self.emit(.adapterStateChanged(state))
      NSLog("[BLE] adapter state=\(state.rawValue)")
    }
  }

  func radioDidDiscover(_ advertisement: BleAdvertisement) {
    onQueue {
      guard !self.isShutdown, self.isScanning else { return }
      let now = self.scanClock()
      let signature = ScanSignature(advertisement)
      let remoteId = advertisement.remoteId
      if var entry = self.scanDedup[remoteId] {
        let changed = entry.signature != signature
        let elapsed: UInt64 = now >= entry.lastForwardedAt
          ? now - entry.lastForwardedAt
          : UInt64.max
        guard changed || elapsed >= Self.scanRSSIRefreshNanos else { return }
        entry.signature = signature
        entry.lastForwardedAt = now
        self.scanDedup[remoteId] = entry
        self.emit(.scanResult(scanId: self.scanId, advertisement: advertisement))
        return
      }
      self.scanDedup[remoteId] = ScanDedupEntry(
        signature: signature,
        lastForwardedAt: now
      )
      self.scanDedupOrder.append(remoteId)
      while self.scanDedupOrder.count > Self.scanDedupCapacity {
        let oldest = self.scanDedupOrder.removeFirst()
        self.scanDedup.removeValue(forKey: oldest)
      }
      self.emit(.scanResult(scanId: self.scanId, advertisement: advertisement))
    }
  }

  func radioDidConnect(remoteId: String, attempt: Int?) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else { return }
      guard let session = self.sessions[canonicalId] else {
        // No live session: only a callback without attempt identity can be a
        // CoreBluetooth state restoration (published as connected, services
        // discovered later by Dart). A tokenized callback belongs to a
        // finished or superseded attempt and must not resurrect a session;
        // retired peers are ignored so old sessions cannot come back either.
        guard attempt == nil, !self.retiredRemoteIds.contains(canonicalId)
        else { return }
        self.generationCounter += 1
        self.sessions[canonicalId] = Session(
          remoteId: canonicalId,
          generation: self.generationCounter,
          phase: .connected,
          services: [],
          connectTimeout: nil,
          cancelTimeout: nil
        )
        NSLog("[BLE] restored connection")
        self.emit(.connected(remoteId: canonicalId))
        return
      }
      if let attempt, attempt != session.generation {
        NSLog("[BLE] ignoring stale connect")
        return
      }
      switch session.phase {
      case .connected:
        return
      case .connecting:
        if var updated = self.sessions[canonicalId] {
          updated.connectTimeout?.cancel()
          updated.connectTimeout = nil
          updated.phase = .connected
          self.sessions[canonicalId] = updated
        }
        NSLog("[BLE] connected id=\(canonicalId)")
        self.emit(.connected(remoteId: canonicalId))
      case .cancelling:
        // A didConnect raced the cancel request. Cancel again, publish the
        // fixed connected -> disconnected sequence and converge immediately.
        if var updated = self.sessions[canonicalId] {
          updated.connectTimeout?.cancel()
          updated.connectTimeout = nil
          self.sessions[canonicalId] = updated
        }
        self.radio.cancelConnection(remoteId: canonicalId)
        self.emit(.connected(remoteId: canonicalId))
        self.emit(.disconnected(remoteId: canonicalId))
        self.cleanupSession(
          remoteId: canonicalId,
          retire: true,
          cancelOnRadio: false,
          emitDisconnected: false
        )
      }
    }
  }

  func radioDidFailToConnect(
    remoteId: String,
    attempt: Int?,
    code: Int?,
    description: String?
  ) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else { return }
      guard let session = self.sessions[canonicalId] else { return }
      if let attempt, attempt != session.generation {
        NSLog("[BLE] ignoring stale connect failure")
        return
      }
      let codeLabel = code.map(String.init) ?? "none"
      NSLog("[BLE] connect failed code=\(codeLabel)")
      self.cleanupSession(
        remoteId: canonicalId,
        retire: true,
        cancelOnRadio: false,
        emitDisconnected: true,
        disconnectCode: code,
        disconnectDescription: description
      )
    }
  }

  func radioDidDisconnect(
    remoteId: String,
    attempt: Int?,
    code: Int?,
    description: String?
  ) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else { return }
      guard let session = self.sessions[canonicalId] else { return }
      if let attempt, attempt != session.generation {
        NSLog("[BLE] ignoring stale disconnect")
        return
      }
      let codeLabel = code.map(String.init) ?? "none"
      NSLog("[BLE] disconnected code=\(codeLabel)")
      self.cleanupSession(
        remoteId: canonicalId,
        retire: true,
        cancelOnRadio: false,
        emitDisconnected: true,
        disconnectCode: code,
        disconnectDescription: description
      )
    }
  }

  func radioDidDiscoverServices(
    remoteId: String,
    services: [BleServiceInfo]?,
    error: BleRadioFailure?
  ) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else { return }
      guard let session = self.sessions[canonicalId], session.phase == .connected else {
        return
      }
      guard let pending = self.pendingDiscoveries[canonicalId],
            pending.generation == session.generation
      else { return }
      self.pendingDiscoveries.removeValue(forKey: canonicalId)
      pending.timeout?.cancel()
      if let error {
        let codeLabel = error.code.map(String.init) ?? "none"
        NSLog("[BLE] discoverServices failed code=\(codeLabel)")
        let message = BleLinkLoss.serviceMessage(
          code: error.code,
          domain: error.domain,
          fallback: error.message
        ) ?? "service discovery failed"
        pending.completion(.failure(BleCentralError(
          code: "discoverServices",
          message: message,
          details: canonicalId
        )))
        return
      }
      let primaryServices = (services ?? []).filter { $0.primary }
      var mtu = self.radio.maximumWriteLength(
        remoteId: canonicalId,
        withoutResponse: true
      )
      if mtu <= 0 {
        mtu = self.radio.maximumWriteLength(
          remoteId: canonicalId,
          withoutResponse: false
        )
      }
      if mtu < 0 { mtu = 0 }
      if var updated = self.sessions[canonicalId],
         updated.generation == session.generation {
        updated.services = primaryServices
        self.sessions[canonicalId] = updated
      }
      NSLog("[BLE] discoverServices mtu=\(mtu) count=\(primaryServices.count)")
      pending.completion(.success(BleDiscoveredServices(
        remoteId: canonicalId,
        mtu: mtu,
        services: primaryServices
      )))
    }
  }

  func radioDidUpdateNotificationState(
    _ ref: BleCharacteristicRef,
    isNotifying: Bool,
    error: BleRadioFailure?
  ) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let session = self.sessions[ref.remoteId], session.phase == .connected else {
        return
      }
      // Always mirror CoreBluetooth's clean `isNotifying` state into
      // `notifyingRefs` on a live session — even when `pendingSetNotifies[ref]`
      // is nil (for example after a timeout or out-of-order supersede) — so
      // `notifyingRefs` never desynchronizes from the peripheral and silently
      // drops notifications.
      if error == nil {
        if isNotifying {
          self.notifyingRefs.insert(ref)
        } else {
          self.notifyingRefs.remove(ref)
        }
      }
      guard let pending = self.pendingSetNotifies[ref],
            pending.generation == session.generation
      else { return }
      if let error {
        self.pendingSetNotifies.removeValue(forKey: ref)
        pending.timeout?.cancel()
        let codeLabel = error.code.map(String.init) ?? "none"
        NSLog("[BLE] setNotifyValue failed code=\(codeLabel)")
        let message = BleLinkLoss.serviceMessage(
          code: error.code,
          domain: error.domain,
          fallback: error.message
        ) ?? "failed to update notification state"
        pending.completion(.failure(BleCentralError(
          code: "setNotifyValue",
          message: message,
          details: ref.remoteId
        )))
        return
      }
      if isNotifying == pending.enable {
        self.pendingSetNotifies.removeValue(forKey: ref)
        self.staleSetNotifyRefs.remove(ref)
        pending.timeout?.cancel()
        pending.completion(.success(true))
        return
      }
      // A mismatched clean transition while a superseded or timed-out request
      // was still in flight belongs to that older transition; keep waiting for
      // the matching transition (bounded by `pending.timeout`). Otherwise the
      // peripheral did not enter the requested state: fail cleanly instead of
      // reporting a false success.
      if pending.supersededPrevious {
        return
      }
      self.pendingSetNotifies.removeValue(forKey: ref)
      pending.timeout?.cancel()
      let targetState = pending.enable ? "enabled" : "disabled"
      pending.completion(.failure(BleCentralError(
        code: "setNotifyValue",
        message: "notification state did not become \(targetState)",
        details: ref.remoteId
      )))
    }
  }

  func radioDidWriteValue(_ ref: BleCharacteristicRef, error: BleRadioFailure?) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let session = self.sessions[ref.remoteId], session.phase == .connected else {
        return
      }
      guard let index = self.pendingWithResponseWrites.firstIndex(where: {
        $0.ref == ref && $0.generation == session.generation
      }) else { return }
      let pending = self.pendingWithResponseWrites.remove(at: index)
      pending.timeout?.cancel()
      if let error {
        let codeLabel = error.code.map(String.init) ?? "none"
        NSLog("[BLE] writeCharacteristic failed code=\(codeLabel)")
        let message = BleLinkLoss.serviceMessage(
          code: error.code,
          domain: error.domain,
          fallback: error.message
        ) ?? "write failed"
        pending.completion(.failure(BleCentralError(
          code: "writeCharacteristic",
          message: message,
          details: ref.remoteId
        )))
        return
      }
      pending.completion(.success(true))
    }
  }

  func radioDidUpdateValue(_ ref: BleCharacteristicRef, value: Data?) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let bytes = value, !bytes.isEmpty else { return }
      guard self.notifyingRefs.contains(ref) else { return }
      guard let session = self.sessions[ref.remoteId], session.phase == .connected else {
        return
      }
      guard self.onNotifications != nil else { return }
      let epoch: Int?
      if let provider = self.notificationEpochProvider {
        guard let currentEpoch = provider() else { return }
        epoch = currentEpoch
      } else {
        epoch = nil
      }
      self.enqueueNotification(
        BleNotification(ref: ref, value: bytes),
        epoch: epoch
      )
    }
  }

  func radioIsReadyToSendWriteWithoutResponse(remoteId: String) {
    onQueue {
      guard !self.isShutdown else { return }
      guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else { return }
      guard let session = self.sessions[canonicalId], session.phase == .connected else {
        return
      }
      let ready = self.pendingWithoutResponseWrites.filter {
        $0.ref.remoteId == canonicalId && $0.generation == session.generation
      }
      guard !ready.isEmpty else { return }
      for pending in ready {
        // CoreBluetooth grants a limited burst of writes without response.
        // Re-check the ready gate after every write and leave the rest queued
        // for the next `peripheralIsReady` callback instead of forcing the
        // whole backlog past the gate.
        guard self.radio.canSendWriteWithoutResponse(remoteId: canonicalId) else {
          break
        }
        guard let index = self.pendingWithoutResponseWrites.firstIndex(
          where: { $0.id == pending.id }
        ) else { continue }
        self.pendingWithoutResponseWrites.remove(at: index)
        pending.timeout?.cancel()
        guard let bytes = pending.bytes else {
          pending.completion(.failure(.disconnected(
            operation: "writeCharacteristic",
            remoteId: canonicalId
          )))
          continue
        }
        pending.bytes = nil
        self.radio.write(pending.ref, value: bytes, withoutResponse: true)
        pending.completion(.success(true))
      }
    }
  }
}
