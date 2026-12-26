import CoreBluetooth
import Foundation

/// CoreBluetooth adapter implementing the narrow `BleRadio` seam.
///
/// Every callback arrives on the dedicated serial queue passed to
/// `CBCentralManager`; the radio keeps no locks and never touches the main
/// queue. `BleCentralService` drives it from that same queue. Disconnecting or
/// losing the adapter releases every retained `CBPeripheral` so stale peers
/// cannot outlive their session.
///
/// Logging is intentionally limited to state transitions and error codes.
/// Characteristic values, writes and notifications are never logged: Wi-Fi
/// credentials and session keys travel over this path.
final class CoreBluetoothRadio: NSObject, BleRadio, CBCentralManagerDelegate, CBPeripheralDelegate {
  static let queueLabel = "io.github.lionelsy.d3200bridge.ble"
  static let restoreIdentifier = "io.github.lionelsy.d3200bridge.ble.central"

  /// Weak so the service owns the radio without a retain cycle. Callbacks
  /// that arrive before the service attaches are held and delivered on the
  /// BLE queue once it does (for example a restored connection).
  ///
  /// The storage, the pending queue and every read/write of them happen only
  /// on the BLE serial queue. Assigning from another thread (or reading)
  /// synchronously hops onto that queue, so a CoreBluetooth callback and a
  /// sink attachment can never race over `pendingDeliveries`.
  private weak var eventSinkStorage: BleRadioEventSink?

  var eventSink: BleRadioEventSink? {
    get {
      onQueueSync { self.eventSinkStorage }
    }
    set {
      onQueueSync { self.attachEventSink(newValue) }
    }
  }

  private let queue: DispatchQueue
  private let queueKey = DispatchSpecificKey<UInt8>()
  private var central: CBCentralManager!
  private var pendingDeliveries: [(BleRadioEventSink) -> Void] = []
  /// Strong references to active, system-connected and restored peripherals.
  /// Delegate callbacks identify a peer by this dictionary, so a late callback
  /// for an old instance is ignored. Scan-only peripherals never enter here.
  private var knownPeers: [String: CBPeripheral] = [:]
  private var peerLinks: [String: PeerLink] = [:]
  private var cancelSettleTimers: [String: DispatchWorkItem] = [:]
  private var serviceDiscoveries: [String: ServiceDiscovery] = [:]
  private var localAttemptCounter = 0

  /// Bounded fallback while waiting for CoreBluetooth's `didDisconnectPeripheral`
  /// after cancelling a pending or active connection. macOS CoreBluetooth may
  /// omit `didDisconnectPeripheral` when cancelling an unconnected pending
  /// connect; without this settle timer `.cancelling` would wedge forever.
  static let cancelSettleTimeoutMs = 1_500

  /// Connection attempt state for one known peer. `attempt` is the token the
  /// service passed to `connect(remoteId:attempt:)`; `nil` is used for
  /// restored or system-connected peers that have no local attempt.
  struct PeerLink: Equatable {
    enum Phase: Equatable {
      case idle
      case connecting
      case connected
      case cancelling
    }

    var phase: Phase = .idle
    var attempt: Int?
    /// New attempt deferred until CoreBluetooth reports the cancelled one.
    var pendingReconnect: Int?
    /// Deferred attempt cancelled before it ever reached CoreBluetooth.
    var cancelledPending: Int?

    init(
      phase: Phase = .idle,
      attempt: Int? = nil,
      pendingReconnect: Int? = nil,
      cancelledPending: Int? = nil
    ) {
      self.phase = phase
      self.attempt = attempt
      self.pendingReconnect = pendingReconnect
      self.cancelledPending = cancelledPending
    }
  }

  enum PeerLinkEvent: Equatable {
    case connect(attempt: Int)
    case cancelConnection
    case didConnect
    case didFailToConnect
    case didDisconnect
    case cancelSettleTimeout
  }

  enum PeerLinkAction: Equatable {
    case connectPeripheral
    case cancelPeripheral
    case publishConnected(attempt: Int?)
    case emitDisconnected(attempt: Int?)
    case emitFailToConnect(attempt: Int?)
  }

  struct PeerLinkTransition: Equatable {
    /// `nil` means the callback dropped the peer and it must leave the
    /// tracked peer tables.
    let link: PeerLink?
    let actions: [PeerLinkAction]
  }

  /// Pure transition for the connect/cancel/reconnect state machine. The
  /// CoreBluetooth callbacks only execute the returned actions, so every
  /// branch is testable without constructing a `CBPeripheral`.
  static func transition(
    link original: PeerLink,
    event: PeerLinkEvent,
    peripheralDisconnected: Bool = false
  ) -> PeerLinkTransition {
    var link = original
    switch event {
    case .connect(let attempt):
      switch link.phase {
      case .idle:
        link.phase = .connecting
        link.attempt = attempt
        link.pendingReconnect = nil
        link.cancelledPending = nil
        return PeerLinkTransition(link: link, actions: [.connectPeripheral])
      case .connected, .connecting:
        if link.attempt == attempt {
          return PeerLinkTransition(link: link, actions: [])
        }
        link.phase = .cancelling
        link.pendingReconnect = attempt
        link.cancelledPending = nil
        return PeerLinkTransition(link: link, actions: [.cancelPeripheral])
      case .cancelling:
        if peripheralDisconnected {
          return PeerLinkTransition(
            link: PeerLink(phase: .connecting, attempt: attempt),
            actions: [.connectPeripheral]
          )
        }
        link.pendingReconnect = attempt
        link.cancelledPending = nil
        return PeerLinkTransition(link: link, actions: [])
      }
    case .cancelConnection:
      switch link.phase {
      case .idle:
        return PeerLinkTransition(link: link, actions: [.cancelPeripheral])
      case .connecting, .connected:
        link.phase = .cancelling
        link.pendingReconnect = nil
        link.cancelledPending = nil
        return PeerLinkTransition(link: link, actions: [.cancelPeripheral])
      case .cancelling:
        if let deferred = link.pendingReconnect {
          link.cancelledPending = deferred
          link.pendingReconnect = nil
        }
        return PeerLinkTransition(link: link, actions: [.cancelPeripheral])
      }
    case .didConnect:
      switch link.phase {
      case .idle:
        link.phase = .connected
        link.attempt = nil
        return PeerLinkTransition(
          link: link,
          actions: [.publishConnected(attempt: nil)]
        )
      case .connecting, .connected:
        if link.phase == .connecting {
          link.phase = .connected
        }
        return PeerLinkTransition(
          link: link,
          actions: [.publishConnected(attempt: link.attempt)]
        )
      case .cancelling:
        var actions: [PeerLinkAction] = []
        if link.pendingReconnect != nil || link.cancelledPending != nil {
          actions.append(.cancelPeripheral)
        }
        actions.append(.publishConnected(attempt: link.attempt))
        return PeerLinkTransition(link: link, actions: actions)
      }
    case .didFailToConnect:
      return terminalTransition(link: link, isDisconnect: false)
    case .didDisconnect:
      return terminalTransition(link: link, isDisconnect: true)
    case .cancelSettleTimeout:
      guard link.phase == .cancelling else {
        return PeerLinkTransition(link: link, actions: [])
      }
      return terminalTransition(link: link, isDisconnect: true)
    }
  }

  private static func terminalTransition(
    link: PeerLink,
    isDisconnect: Bool
  ) -> PeerLinkTransition {
    func emit(_ attempt: Int?) -> PeerLinkAction {
      isDisconnect
        ? .emitDisconnected(attempt: attempt)
        : .emitFailToConnect(attempt: attempt)
    }
    switch link.phase {
    case .cancelling:
      if let reconnect = link.pendingReconnect {
        return PeerLinkTransition(
          link: PeerLink(phase: .connecting, attempt: reconnect),
          actions: [.connectPeripheral]
        )
      }
      return PeerLinkTransition(
        link: nil,
        actions: [emit(link.cancelledPending ?? link.attempt)]
      )
    case .connecting, .connected:
      return PeerLinkTransition(link: nil, actions: [emit(link.attempt)])
    case .idle:
      return PeerLinkTransition(link: nil, actions: [emit(nil)])
    }
  }

  /// Pure aggregation for one GATT discovery request. Production wires
  /// `CBService`/`CBCharacteristic` identity into it; tests can exercise the
  /// out-of-order and duplicate callback rules with plain values.
  struct ServiceDiscoveryAccumulator<
    ServiceKey: Hashable, Service, Characteristic
  > {
    let orderedServices: [Service]
    let orderedKeys: [ServiceKey]
    private(set) var pendingKeys: Set<ServiceKey>
    private(set) var characteristicsByKey: [ServiceKey: [Characteristic]]

    init(orderedServices: [Service], key: (Service) -> ServiceKey) {
      let keys = orderedServices.map(key)
      self.orderedServices = orderedServices
      self.orderedKeys = keys
      self.pendingKeys = Set(keys)
      self.characteristicsByKey = [:]
    }

    var isComplete: Bool { pendingKeys.isEmpty }

    /// Records a response only for a still-pending service; unknown or
    /// duplicate callbacks are ignored.
    @discardableResult
    mutating func record(
      _ characteristics: [Characteristic],
      for key: ServiceKey
    ) -> Bool {
      guard pendingKeys.remove(key) != nil else { return false }
      characteristicsByKey[key] = characteristics
      return true
    }
  }

  typealias ServiceDiscovery = ServiceDiscoveryAccumulator<
    ObjectIdentifier, CBService, CBCharacteristic
  >

  init(queue: DispatchQueue) {
    self.queue = queue
    super.init()
    queue.setSpecific(key: queueKey, value: 1)
    let options: [String: Any] = [
      CBCentralManagerOptionShowPowerAlertKey: true,
      CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
    ]
    // Pass the delegate at creation so a state-restoration callback cannot
    // race a separate delegate assignment.
    self.central = CBCentralManager(
      delegate: self,
      queue: queue,
      options: options
    )
  }

  var state: BleAdapterState {
    onQueueSync { Self.mapState(self.central.state) }
  }

  private func onQueueSync<T>(_ work: () -> T) -> T {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return work()
    }
    return queue.sync(execute: work)
  }

  private func attachEventSink(_ sink: BleRadioEventSink?) {
    eventSinkStorage = sink
    guard let sink, !pendingDeliveries.isEmpty else { return }
    let pending = pendingDeliveries
    pendingDeliveries.removeAll(keepingCapacity: true)
    for deliver in pending {
      deliver(sink)
    }
  }

  /// Maps CoreBluetooth manager states to the Dart-visible adapter state.
  static func mapState(_ managerState: CBManagerState) -> BleAdapterState {
    switch managerState {
    case .unknown:
      return .unknown
    case .resetting:
      return .turningOn
    case .unsupported:
      return .unavailable
    case .unauthorized:
      return .unauthorized
    case .poweredOff:
      return .off
    case .poweredOn:
      return .on
    @unknown default:
      return .unknown
    }
  }

  // MARK: - Scanning

  func startScan(allowDuplicates: Bool) {
    guard central.state == .poweredOn else { return }
    central.scanForPeripherals(
      withServices: nil,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
    )
  }

  func stopScan() {
    central.stopScan()
  }

  // MARK: - Connection

  /// Plain input for the restored-state decision, kept free of CoreBluetooth
  /// types so the policy can be tested without creating a central manager.
  struct RestoredPeerState: Equatable {
    let remoteId: String
    let isConnected: Bool
  }

  enum RestoredPeerAction: Equatable {
    case publishConnected(remoteId: String)
    case retainIdle(remoteId: String)
  }

  /// Connected restored peers are published; unconnected ones stay retained
  /// for a later explicit connect but are never auto-reconnected.
  static func restoredActions(
    for peers: [RestoredPeerState]
  ) -> [RestoredPeerAction] {
    peers.map { peer in
      peer.isConnected
        ? .publishConnected(remoteId: peer.remoteId)
        : .retainIdle(remoteId: peer.remoteId)
    }
  }

  /// Plain description of one characteristic for the pure GATT tree builder.
  struct DiscoveredCharacteristicInput: Equatable {
    let uuid: String
    let properties: BleCharacteristicProperties
  }

  /// Plain description of one discovered service for the pure GATT builder.
  struct DiscoveredServiceInput: Equatable {
    let uuid: String
    let primary: Bool
    let characteristics: [DiscoveredCharacteristicInput]
  }

  /// Builds the `discoverServices` tree from plain descriptors, expanding
  /// UUIDs and preserving service and characteristic order.
  static func makeServiceInfos(
    _ inputs: [DiscoveredServiceInput]
  ) -> [BleServiceInfo] {
    inputs.map { input in
      BleServiceInfo(
        uuid: expandUuid(input.uuid),
        primary: input.primary,
        characteristics: input.characteristics.map { characteristic in
          BleCharacteristicInfo(
            uuid: expandUuid(characteristic.uuid),
            properties: characteristic.properties
          )
        }
      )
    }
  }

  /// Normalises a CoreBluetooth callback error for the radio seam: link-loss
  /// `CBError` codes report the exact Dart contract text; other failures keep
  /// their numeric code and localized description.
  static func failure(from error: Error) -> BleRadioFailure {
    let nsError = error as NSError
    if nsError.domain == CBErrorDomain,
      BleLinkLoss.isLinkLossCode(nsError.code)
    {
      return BleRadioFailure(
        code: nsError.code,
        message: BleLinkLoss.contractMessage,
        domain: nsError.domain
      )
    }
    return BleRadioFailure(
      code: nsError.code,
      message: nsError.localizedDescription,
      domain: nsError.domain
    )
  }

  /// Untagged connect used by the protocol's original seam. The service
  /// always calls `connect(remoteId:attempt:)`; the generated negative token
  /// keeps this path on the same attempt-tracking state machine.
  @discardableResult
  func connect(remoteId: String) -> Bool {
    localAttemptCounter -= 1
    return connect(remoteId: remoteId, attempt: localAttemptCounter)
  }

  @discardableResult
  func connect(remoteId: String, attempt: Int) -> Bool {
    guard let canonicalId = BleUUID.normalizeRemoteId(remoteId) else {
      return false
    }
    let target: CBPeripheral
    if let existing = knownPeers[canonicalId] {
      target = existing
    } else {
      guard let uuid = UUID(uuidString: canonicalId) else { return false }
      guard
        let found = central.retrievePeripherals(withIdentifiers: [uuid]).first
      else {
        return false
      }
      knownPeers[canonicalId] = found
      found.delegate = self
      target = found
    }
    let transition = Self.transition(
      link: peerLinks[canonicalId] ?? PeerLink(),
      event: .connect(attempt: attempt),
      peripheralDisconnected: target.state == .disconnected
    )
    if let next = transition.link {
      peerLinks[canonicalId] = next
      if next.phase == .cancelling {
        scheduleCancelSettleTimer(for: canonicalId, peripheral: target)
      } else {
        cancelSettleTimer(for: canonicalId)
      }
    }
    for action in transition.actions {
      switch action {
      case .connectPeripheral:
        central.connect(target, options: nil)
      case .cancelPeripheral:
        central.cancelPeripheralConnection(target)
      default:
        break
      }
    }
    return true
  }

  func cancelConnection(remoteId: String) {
    guard
      let canonicalId = BleUUID.normalizeRemoteId(remoteId),
      let peripheral = knownPeers[canonicalId]
    else { return }
    let transition = Self.transition(
      link: peerLinks[canonicalId] ?? PeerLink(),
      event: .cancelConnection
    )
    if let next = transition.link {
      peerLinks[canonicalId] = next
      if next.phase == .cancelling {
        scheduleCancelSettleTimer(for: canonicalId, peripheral: peripheral)
      } else {
        cancelSettleTimer(for: canonicalId)
      }
    }
    if transition.actions.contains(.cancelPeripheral) {
      central.cancelPeripheralConnection(peripheral)
    }
  }

  private func scheduleCancelSettleTimer(
    for remoteId: String,
    peripheral: CBPeripheral
  ) {
    cancelSettleTimers[remoteId]?.cancel()
    let work = DispatchWorkItem { [weak self, weak peripheral] in
      guard let self, let peripheral else { return }
      self.handleCancelSettleTimeout(remoteId: remoteId, peripheral: peripheral)
    }
    cancelSettleTimers[remoteId] = work
    queue.asyncAfter(
      deadline: .now() + .milliseconds(Self.cancelSettleTimeoutMs),
      execute: work
    )
  }

  private func cancelSettleTimer(for remoteId: String) {
    cancelSettleTimers.removeValue(forKey: remoteId)?.cancel()
  }

  private func handleCancelSettleTimeout(
    remoteId id: String,
    peripheral: CBPeripheral
  ) {
    cancelSettleTimers.removeValue(forKey: id)
    guard Self.isCurrentPeer(knownPeers[id], callback: peripheral) else {
      return
    }
    guard let currentLink = peerLinks[id], currentLink.phase == .cancelling else {
      return
    }
    if peripheral.state == .connected {
      central.cancelPeripheralConnection(peripheral)
      scheduleCancelSettleTimer(for: id, peripheral: peripheral)
      return
    }
    let transition = Self.transition(
      link: currentLink,
      event: .cancelSettleTimeout
    )
    if let nextLink = transition.link {
      if transition.actions.contains(.connectPeripheral),
        let reconnect = nextLink.attempt
      {
        peerLinks[id] = PeerLink(phase: .connecting, attempt: reconnect)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        return
      }
      peerLinks[id] = nextLink
      return
    }
    dropPeer(id, peripheral: peripheral)
    for action in transition.actions {
      if case .emitDisconnected(let attempt) = action {
        emitTerminal(
          remoteId: id,
          attempt: attempt,
          error: nil,
          isDisconnect: true
        )
      }
    }
  }

  // MARK: - GATT

  func discoverServices(remoteId: String) {
    let canonicalId = BleUUID.normalizeRemoteId(remoteId)
    guard
      let id = canonicalId,
      let peripheral = knownPeers[id],
      peripheral.state == .connected
    else {
      emit { sink in
        sink.radioDidDiscoverServices(
          remoteId: canonicalId ?? remoteId,
          services: nil,
          error: BleRadioFailure(
            code: nil,
            message: "device is disconnected"
          )
        )
      }
      return
    }
    // A new request supersedes any previous unfinished discovery for this
    // peripheral; callbacks from the old attempt are ignored.
    serviceDiscoveries.removeValue(forKey: id)
    peripheral.discoverServices(nil)
  }

  func setNotify(_ ref: BleCharacteristicRef, enabled: Bool) {
    guard
      let peripheral = knownPeers[ref.remoteId],
      peripheral.state == .connected,
      let characteristic = Self.findCharacteristic(ref, on: peripheral)
    else {
      emit { sink in
        sink.radioDidUpdateNotificationState(
          ref,
          isNotifying: false,
          error: BleRadioFailure(
            code: nil,
            message: "device is disconnected"
          )
        )
      }
      return
    }
    peripheral.setNotifyValue(enabled, for: characteristic)
  }

  func write(_ ref: BleCharacteristicRef, value: Data, withoutResponse: Bool) {
    guard
      let peripheral = knownPeers[ref.remoteId],
      peripheral.state == .connected,
      let characteristic = Self.findCharacteristic(ref, on: peripheral)
    else {
      emit { sink in
        sink.radioDidWriteValue(
          ref,
          error: BleRadioFailure(
            code: nil,
            message: "device is disconnected"
          )
        )
      }
      return
    }
    peripheral.writeValue(
      value,
      for: characteristic,
      type: withoutResponse ? .withoutResponse : .withResponse
    )
  }

  func maximumWriteLength(remoteId: String, withoutResponse: Bool) -> Int {
    guard
      let canonicalId = BleUUID.normalizeRemoteId(remoteId),
      let peripheral = knownPeers[canonicalId],
      peripheral.state == .connected
    else { return 0 }
    return peripheral.maximumWriteValueLength(
      for: withoutResponse ? .withoutResponse : .withResponse
    )
  }

  func canSendWriteWithoutResponse(remoteId: String) -> Bool {
    guard
      let canonicalId = BleUUID.normalizeRemoteId(remoteId),
      let peripheral = knownPeers[canonicalId],
      peripheral.state == .connected
    else { return false }
    return peripheral.canSendWriteWithoutResponse
  }

  func systemConnectedRemoteIds(serviceUuid: String) -> [String] {
    guard
      central.state == .poweredOn,
      !serviceUuid.isEmpty,
      let normalized = BleUUID.normalize(serviceUuid)
    else { return [] }
    let service = CBUUID(string: normalized)
    let peripherals = central.retrieveConnectedPeripherals(withServices: [service])
    var ids: [String] = []
    var seen = Set<String>()
    for peripheral in peripherals {
      let id = peripheral.identifier.uuidString
      if knownPeers[id] == nil {
        knownPeers[id] = peripheral
      }
      knownPeers[id]?.delegate = self
      if seen.insert(id).inserted {
        ids.append(id)
      }
    }
    return ids
  }

  // MARK: - CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    let managerState = central.state
    let mapped = Self.mapState(managerState)
    switch managerState {
    case .poweredOff, .resetting, .unauthorized, .unsupported:
      releaseAllPeers()
    default:
      break
    }
    let stateLabel = mapped.rawValue
    NSLog("[BLE] adapter state=\(stateLabel)")
    emit { $0.radioDidUpdateState(mapped) }
  }

  func centralManager(
    _ central: CBCentralManager,
    willRestoreState dict: [String: Any]
  ) {
    let restored =
      dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    let actions = Self.restoredActions(for: restored.map { peripheral in
      RestoredPeerState(
        remoteId: peripheral.identifier.uuidString,
        isConnected: peripheral.state == .connected
      )
    })
    for (peripheral, action) in zip(restored, actions) {
      let id = peripheral.identifier.uuidString
      knownPeers[id] = peripheral
      peripheral.delegate = self
      switch action {
      case .publishConnected:
        peerLinks[id] = PeerLink(phase: .connected)
        emit { $0.radioDidConnect(remoteId: id, attempt: nil) }
      case .retainIdle:
        // Retain the reference for a later explicit connect, but never
        // reconnect it automatically.
        peerLinks[id] = PeerLink(phase: .idle)
      }
    }
    NSLog("[BLE] restored peers=\(restored.count)")
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    let advertisement = Self.makeAdvertisement(
      peripheral: peripheral,
      advertisementData: advertisementData,
      rssi: RSSI
    )
    emit { $0.radioDidDiscover(advertisement) }
  }

  func centralManager(
    _ central: CBCentralManager,
    didConnect peripheral: CBPeripheral
  ) {
    let id = peripheral.identifier.uuidString
    // Only a peer we are actively tracking may become connected; a late
    // callback after the adapter cleared its peers is ignored.
    guard Self.isCurrentPeer(knownPeers[id], callback: peripheral) else {
      return
    }
    peripheral.delegate = self
    let transition = Self.transition(
      link: peerLinks[id] ?? PeerLink(),
      event: .didConnect
    )
    if let next = transition.link {
      peerLinks[id] = next
    }
    for action in transition.actions {
      switch action {
      case .cancelPeripheral:
        // A connection completed while a cancel was in flight. Cancel again
        // when a newer attempt is waiting or the deferred one was cancelled.
        central.cancelPeripheralConnection(peripheral)
      case .publishConnected(let attempt):
        emit { $0.radioDidConnect(remoteId: id, attempt: attempt) }
      default:
        break
      }
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didFailToConnect peripheral: CBPeripheral,
    error: Error?
  ) {
    let id = peripheral.identifier.uuidString
    // Identity filter: a callback from an old peripheral instance must not
    // tear down a newer session for the same identifier.
    guard Self.isCurrentPeer(knownPeers[id], callback: peripheral) else {
      return
    }
    let nsError = error.map { $0 as NSError }
    if let nsError {
      NSLog("[BLE] connect failed code=\(nsError.code)")
    }
    handleTerminalFailure(
      remoteId: id,
      peripheral: peripheral,
      error: nsError,
      isDisconnect: false
    )
  }

  func centralManager(
    _ central: CBCentralManager,
    didDisconnectPeripheral peripheral: CBPeripheral,
    error: Error?
  ) {
    let id = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[id], callback: peripheral) else {
      return
    }
    let nsError = error.map { $0 as NSError }
    if let nsError {
      NSLog("[BLE] disconnected code=\(nsError.code)")
    }
    handleTerminalFailure(
      remoteId: id,
      peripheral: peripheral,
      error: nsError,
      isDisconnect: true
    )
  }

  /// Resolves a terminal connect/disconnect callback against the peer's
  /// attempt state. When a newer attempt was deferred behind an in-flight
  /// cancel, the cancelled attempt's callback is swallowed, the peer stays
  /// retained and the deferred connect starts. Otherwise the peer is dropped
  /// and the callback is forwarded with its owning attempt token.
  private func handleTerminalFailure(
    remoteId id: String,
    peripheral: CBPeripheral,
    error: NSError?,
    isDisconnect: Bool
  ) {
    let event: PeerLinkEvent = isDisconnect ? .didDisconnect : .didFailToConnect
    let transition = Self.transition(
      link: peerLinks[id] ?? PeerLink(),
      event: event
    )
    if let nextLink = transition.link {
      if transition.actions.contains(.connectPeripheral),
        let reconnect = nextLink.attempt
      {
        cancelSettleTimer(for: id)
        peerLinks[id] = PeerLink(phase: .connecting, attempt: reconnect)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        return
      }
      if nextLink.phase != .cancelling {
        cancelSettleTimer(for: id)
      }
      peerLinks[id] = nextLink
      return
    }
    dropPeer(id, peripheral: peripheral)
    for action in transition.actions {
      switch action {
      case .emitDisconnected(let attempt):
        emitTerminal(
          remoteId: id,
          attempt: attempt,
          error: error,
          isDisconnect: true
        )
      case .emitFailToConnect(let attempt):
        emitTerminal(
          remoteId: id,
          attempt: attempt,
          error: error,
          isDisconnect: false
        )
      default:
        break
      }
    }
  }

  private func emitTerminal(
    remoteId: String,
    attempt: Int?,
    error: NSError?,
    isDisconnect: Bool
  ) {
    emit { sink in
      if isDisconnect {
        sink.radioDidDisconnect(
          remoteId: remoteId,
          attempt: attempt,
          code: error?.code,
          description: error?.localizedDescription
        )
      } else {
        sink.radioDidFailToConnect(
          remoteId: remoteId,
          attempt: attempt,
          code: error?.code,
          description: error?.localizedDescription
        )
      }
    }
  }

  // MARK: - CBPeripheralDelegate

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    if let error {
      serviceDiscoveries.removeValue(forKey: remoteId)
      let failure = Self.failure(from: error)
      let codeLabel = failure.code.map(String.init) ?? "none"
      NSLog("[BLE] service discovery failed code=\(codeLabel)")
      emit { sink in
        sink.radioDidDiscoverServices(
          remoteId: remoteId,
          services: nil,
          error: failure
        )
      }
      return
    }
    let primaryServices = (peripheral.services ?? []).filter { $0.isPrimary }
    guard !primaryServices.isEmpty else {
      serviceDiscoveries.removeValue(forKey: remoteId)
      emit { sink in
        sink.radioDidDiscoverServices(
          remoteId: remoteId,
          services: [],
          error: nil
        )
      }
      return
    }
    serviceDiscoveries[remoteId] = ServiceDiscovery(
      orderedServices: primaryServices,
      key: { ObjectIdentifier($0) }
    )
    for service in primaryServices {
      peripheral.discoverCharacteristics(nil, for: service)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    guard var discovery = serviceDiscoveries[remoteId] else { return }
    let key = ObjectIdentifier(service)
    guard discovery.pendingKeys.contains(key) else { return }
    if let error {
      serviceDiscoveries.removeValue(forKey: remoteId)
      let failure = Self.failure(from: error)
      let codeLabel = failure.code.map(String.init) ?? "none"
      NSLog("[BLE] characteristic discovery failed code=\(codeLabel)")
      emit { sink in
        sink.radioDidDiscoverServices(
          remoteId: remoteId,
          services: nil,
          error: failure
        )
      }
      return
    }
    guard discovery.record(service.characteristics ?? [], for: key) else {
      return
    }
    guard discovery.isComplete else {
      serviceDiscoveries[remoteId] = discovery
      return
    }
    serviceDiscoveries.removeValue(forKey: remoteId)
    let inputs = discovery.orderedKeys.enumerated().map { index, key in
      let discoveredService = discovery.orderedServices[index]
      let characteristics =
        discovery.characteristicsByKey[key]
        ?? discoveredService.characteristics
        ?? []
      return DiscoveredServiceInput(
        uuid: discoveredService.uuid.uuidString,
        primary: discoveredService.isPrimary,
        characteristics: characteristics.map { characteristic in
          DiscoveredCharacteristicInput(
            uuid: characteristic.uuid.uuidString,
            properties: Self.properties(from: characteristic.properties)
          )
        }
      )
    }
    let services = Self.makeServiceInfos(inputs)
    emit { sink in
      sink.radioDidDiscoverServices(
        remoteId: remoteId,
        services: services,
        error: nil
      )
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    let ref = Self.makeRef(peripheral: peripheral, characteristic: characteristic)
    let failure: BleRadioFailure?
    if let error {
      let normalized = Self.failure(from: error)
      let codeLabel = normalized.code.map(String.init) ?? "none"
      NSLog("[BLE] notification state failed code=\(codeLabel)")
      failure = normalized
    } else {
      failure = nil
    }
    emit { sink in
      sink.radioDidUpdateNotificationState(
        ref,
        isNotifying: characteristic.isNotifying,
        error: failure
      )
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    if let error {
      let nsError = error as NSError
      NSLog("[BLE] notification failed code=\(nsError.code)")
      return
    }
    // Only notifications enabled by this app reach the data plane, and empty
    // payloads carry nothing. The service also filters by its own set of
    // notifying characteristics.
    guard characteristic.isNotifying else { return }
    guard let bytes = characteristic.value, !bytes.isEmpty else { return }
    let ref = Self.makeRef(peripheral: peripheral, characteristic: characteristic)
    emit { $0.radioDidUpdateValue(ref, value: bytes) }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didWriteValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    let ref = Self.makeRef(peripheral: peripheral, characteristic: characteristic)
    let failure: BleRadioFailure?
    if let error {
      let normalized = Self.failure(from: error)
      let codeLabel = normalized.code.map(String.init) ?? "none"
      NSLog("[BLE] write failed code=\(codeLabel)")
      failure = normalized
    } else {
      failure = nil
    }
    emit { $0.radioDidWriteValue(ref, error: failure) }
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    let remoteId = peripheral.identifier.uuidString
    guard Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) else {
      return
    }
    emit { $0.radioIsReadyToSendWriteWithoutResponse(remoteId: remoteId) }
  }

  // MARK: - Advertisement decoding

  static func makeAdvertisement(
    peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) -> BleAdvertisement {
    decodeAdvertisement(
      remoteId: peripheral.identifier.uuidString,
      platformName: peripheral.name,
      advertisementData: advertisementData,
      rssi: RSSI.intValue
    )
  }

  /// Pure advertisement dictionary decoder. Accepts CoreBluetooth objects
  /// (`CBUUID`, `NSData`, `NSNumber`) and their plain bridges (`String`,
  /// `Data`) so RunnerTests can exercise the decoding rules without creating
  /// CoreBluetooth objects.
  static func decodeAdvertisement(
    remoteId: String,
    platformName: String?,
    advertisementData: [String: Any],
    rssi: Int
  ) -> BleAdvertisement {
    let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
    let connectable =
      boolValue(advertisementData[CBAdvertisementDataIsConnectable]) ?? false
    let txPowerLevel = intValue(
      advertisementData[CBAdvertisementDataTxPowerLevelKey]
    )
    let manufacturerData = dataValue(
      advertisementData[CBAdvertisementDataManufacturerDataKey]
    )
    let rawServices = advertisementData[CBAdvertisementDataServiceUUIDsKey]
    var serviceUuids: [String] = []
    if let list = rawServices as? [CBUUID] {
      serviceUuids = list.map { expandUuid($0) }
    } else if let list = rawServices as? [String] {
      serviceUuids = list.map { expandUuid($0) }
    } else if let list = rawServices as? NSArray {
      serviceUuids = list.compactMap { element in
        if let uuid = element as? CBUUID { return expandUuid(uuid) }
        if let raw = element as? String { return expandUuid(raw) }
        return nil
      }
    }
    var serviceData: [String: Data] = [:]
    let rawServiceData = advertisementData[CBAdvertisementDataServiceDataKey]
    if let mapped = rawServiceData as? [CBUUID: Data] {
      for (uuid, bytes) in mapped {
        serviceData[expandUuid(uuid)] = bytes
      }
    } else if let mapped = rawServiceData as? [String: Data] {
      for (uuid, bytes) in mapped {
        serviceData[expandUuid(uuid)] = bytes
      }
    } else if let dictionary = rawServiceData as? NSDictionary {
      for (rawKey, rawValue) in dictionary {
        let uuid: String
        if let key = rawKey as? CBUUID {
          uuid = expandUuid(key)
        } else if let key = rawKey as? String {
          uuid = expandUuid(key)
        } else {
          continue
        }
        guard let bytes = dataValue(rawValue) else { continue }
        serviceData[uuid] = bytes
      }
    }
    return BleAdvertisement(
      remoteId: remoteId,
      platformName: platformName,
      advName: advName,
      connectable: connectable,
      rssi: rssi,
      txPowerLevel: txPowerLevel,
      manufacturerData: manufacturerData,
      serviceUuids: serviceUuids,
      serviceData: serviceData
    )
  }

  // MARK: - Helpers

  /// Instance-identity filter for CoreBluetooth callbacks: a stale callback
  /// from an older `CBPeripheral` object for the same identifier is ignored.
  static func isCurrentPeer(
    _ known: AnyObject?,
    callback: AnyObject
  ) -> Bool {
    guard let known else { return false }
    return known === callback
  }

  static func expandUuid(_ uuid: CBUUID) -> String {
    expandUuid(uuid.uuidString)
  }

  static func expandUuid(_ uuidString: String) -> String {
    BleUUID.normalize(uuidString) ?? uuidString.lowercased()
  }

  static func properties(
    from raw: CBCharacteristicProperties
  ) -> BleCharacteristicProperties {
    BleCharacteristicProperties(
      read: raw.contains(.read),
      write: raw.contains(.write),
      writeWithoutResponse: raw.contains(.writeWithoutResponse),
      notify: raw.contains(.notify),
      indicate: raw.contains(.indicate)
    )
  }

  private static func findCharacteristic(
    _ ref: BleCharacteristicRef,
    on peripheral: CBPeripheral
  ) -> CBCharacteristic? {
    guard let services = peripheral.services else { return nil }
    for service in services
      where expandUuid(service.uuid) == ref.serviceUuid {
      guard let characteristics = service.characteristics else { continue }
      for characteristic in characteristics
        where expandUuid(characteristic.uuid) == ref.characteristicUuid {
        return characteristic
      }
    }
    return nil
  }

  private static func makeRef(
    peripheral: CBPeripheral,
    characteristic: CBCharacteristic
  ) -> BleCharacteristicRef {
    let serviceUuid: String
    if let service = characteristic.service {
      serviceUuid = expandUuid(service.uuid)
    } else if let service = peripheral.services?.first(where: { candidate in
      candidate.characteristics?.contains(where: { $0 === characteristic }) ?? false
    }) {
      serviceUuid = expandUuid(service.uuid)
    } else {
      serviceUuid = ""
    }
    return BleCharacteristicRef(
      remoteId: peripheral.identifier.uuidString,
      serviceUuid: serviceUuid,
      characteristicUuid: expandUuid(characteristic.uuid)
    )
  }

  private static func boolValue(_ raw: Any?) -> Bool? {
    if let number = raw as? NSNumber { return number.boolValue }
    if let flag = raw as? Bool { return flag }
    return nil
  }

  private static func intValue(_ raw: Any?) -> Int? {
    if let number = raw as? NSNumber { return number.intValue }
    if let value = raw as? Int { return value }
    return nil
  }

  private static func dataValue(_ raw: Any?) -> Data? {
    if let data = raw as? Data { return data }
    if let data = raw as? NSData { return data as Data }
    return nil
  }

  private func emit(_ delivery: @escaping (BleRadioEventSink) -> Void) {
    if let sink = eventSinkStorage {
      delivery(sink)
    } else {
      pendingDeliveries.append(delivery)
    }
  }

  private func dropPeer(_ remoteId: String, peripheral: CBPeripheral) {
    if Self.isCurrentPeer(knownPeers[remoteId], callback: peripheral) {
      cancelSettleTimer(for: remoteId)
      peripheral.delegate = nil
      knownPeers.removeValue(forKey: remoteId)
      peerLinks.removeValue(forKey: remoteId)
    }
    serviceDiscoveries.removeValue(forKey: remoteId)
  }

  private func releaseAllPeers() {
    guard
      !knownPeers.isEmpty
        || !serviceDiscoveries.isEmpty
        || !peerLinks.isEmpty
        || !cancelSettleTimers.isEmpty
    else { return }
    for timer in cancelSettleTimers.values {
      timer.cancel()
    }
    cancelSettleTimers.removeAll()
    for peer in knownPeers.values {
      peer.delegate = nil
    }
    knownPeers.removeAll()
    peerLinks.removeAll()
    serviceDiscoveries.removeAll()
  }
}
