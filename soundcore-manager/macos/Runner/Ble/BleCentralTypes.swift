import Foundation

// MARK: - Adapter and connection states

/// The adapter states Dart sees over `soundcore/ble`. Raw values are the wire
/// strings carried by `adapterStateChanged`.
enum BleAdapterState: String, Equatable, CaseIterable {
  case unknown
  case unavailable
  case unauthorized
  case turningOn
  case on
  case turningOff
  case off
}

/// CoreBluetooth manager states in their documented raw-value order. Kept
/// separate from CoreBluetooth so the state mapping can be tested without a
/// radio or a central manager, and so only `CoreBluetoothRadio.swift` imports
/// CoreBluetooth.
enum BleManagerState: Int, Equatable, CaseIterable {
  case unknown = 0
  case resetting = 1
  case unsupported = 2
  case unauthorized = 3
  case poweredOff = 4
  case poweredOn = 5

  var adapterState: BleAdapterState {
    switch self {
    case .unknown: return .unknown
    case .resetting: return .turningOn
    case .unsupported: return .unavailable
    case .unauthorized: return .unauthorized
    case .poweredOff: return .off
    case .poweredOn: return .on
    }
  }
}

extension BleAdapterState {
  /// Maps a CoreBluetooth manager state by its raw value. Unknown raw values
  /// fail closed to `unknown`.
  init(managerStateRawValue: Int) {
    self = BleManagerState(rawValue: managerStateRawValue)?.adapterState ?? .unknown
  }
}

enum BleConnectionState: String, Equatable {
  case connected
  case disconnected
}

// MARK: - UUID normalization

/// Pure UUID helpers shared by the channel and the radio adapter.
///
/// Wire format for service/characteristic/service-data UUIDs is the expanded,
/// lowercase 128-bit hyphenated form. `remote_id` values are CBPeripheral
/// identifiers, emitted as `UUID.uuidString` (uppercase 8-4-4-4-12). Inputs
/// accept either case and 32 unhyphenated hexadecimal digits; short 16/32-bit
/// UUIDs expand with the Bluetooth base UUID exactly like the Dart `Guid`.
enum BleUUID {
  /// `0000` + 4 hex digits followed by this suffix becomes the 128-bit form.
  private static let baseUuidSuffix = "00001000800000805f9b34fb"
  private static let zeroHex = String(repeating: "0", count: 32)

  /// Expands a 4/8/32/36-character UUID to lowercase
  /// `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`. Only a truly empty input maps to
  /// the all-zero UUID (matching the Dart `Guid` behavior); a non-empty input
  /// that becomes empty after stripping hyphens (for example `"-"`) is
  /// invalid, as it is in Dart. Invalid input is nil.
  static func normalize(_ input: String) -> String? {
    if input.isEmpty {
      return format128(zeroHex)
    }
    let stripped = input.replacingOccurrences(of: "-", with: "").lowercased()
    guard isAsciiHex(stripped) else { return nil }
    switch stripped.count {
    case 4:
      return format128("0000" + stripped + baseUuidSuffix)
    case 8:
      return format128(stripped + baseUuidSuffix)
    case 32:
      return format128(stripped)
    default:
      return nil
    }
  }

  /// Alias for `normalize(_:)`.
  static func expand(_ input: String) -> String? {
    normalize(input)
  }

  /// Alias for `normalize(_:)`.
  static func canonicalUuid(_ input: String) -> String? {
    normalize(input)
  }

  /// Canonicalizes a remote identifier: 32 hexadecimal digits with optional
  /// hyphens, any case, emitted uppercase as 8-4-4-4-12. Returns nil for
  /// anything else (including an empty string).
  static func normalizeRemoteId(_ input: String) -> String? {
    let stripped = input.replacingOccurrences(of: "-", with: "")
    guard stripped.count == 32, isAsciiHex(stripped) else { return nil }
    return format128(stripped.lowercased()).uppercased()
  }

  /// Alias for `normalizeRemoteId(_:)`.
  static func canonicalRemoteId(_ input: String) -> String? {
    normalizeRemoteId(input)
  }

  private static func format128(_ hex32: String) -> String {
    let hex = hex32.lowercased()
    let a = hex.prefix(8)
    let b = hex.dropFirst(8).prefix(4)
    let c = hex.dropFirst(12).prefix(4)
    let d = hex.dropFirst(16).prefix(4)
    let e = hex.dropFirst(20).prefix(12)
    return "\(a)-\(b)-\(c)-\(d)-\(e)"
  }

  private static func isAsciiHex(_ value: String) -> Bool {
    !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
      switch scalar.value {
      case 48...57, 65...70, 97...102:
        return true
      default:
        return false
      }
    }
  }
}

// MARK: - GATT and advertisement payloads

struct BleCharacteristicProperties: Equatable {
  let read: Bool
  let write: Bool
  let writeWithoutResponse: Bool
  let notify: Bool
  let indicate: Bool

  init(
    read: Bool = false,
    write: Bool = false,
    writeWithoutResponse: Bool = false,
    notify: Bool = false,
    indicate: Bool = false
  ) {
    self.read = read
    self.write = write
    self.writeWithoutResponse = writeWithoutResponse
    self.notify = notify
    self.indicate = indicate
  }

  var dictionary: [String: Any] {
    [
      "read": read,
      "write": write,
      "write_without_response": writeWithoutResponse,
      "notify": notify,
      "indicate": indicate,
    ]
  }
}

struct BleCharacteristicInfo: Equatable {
  let uuid: String
  let properties: BleCharacteristicProperties

  init(uuid: String, properties: BleCharacteristicProperties) {
    self.uuid = BleUUID.normalize(uuid) ?? uuid.lowercased()
    self.properties = properties
  }

  var dictionary: [String: Any] {
    [
      "uuid": uuid,
      "properties": properties.dictionary,
    ]
  }
}

struct BleServiceInfo: Equatable {
  let uuid: String
  let primary: Bool
  let characteristics: [BleCharacteristicInfo]

  init(
    uuid: String,
    primary: Bool = true,
    characteristics: [BleCharacteristicInfo] = []
  ) {
    self.uuid = BleUUID.normalize(uuid) ?? uuid.lowercased()
    self.primary = primary
    self.characteristics = characteristics
  }

  var dictionary: [String: Any] {
    [
      "uuid": uuid,
      "primary": primary,
      "characteristics": characteristics.map { $0.dictionary },
    ]
  }
}

/// Identifies one GATT characteristic on one peripheral. Every component is
/// canonicalized so lookups work regardless of case or short-form input.
struct BleCharacteristicRef: Equatable, Hashable {
  let remoteId: String
  let serviceUuid: String
  let characteristicUuid: String

  init(remoteId: String, serviceUuid: String, characteristicUuid: String) {
    self.remoteId = BleUUID.normalizeRemoteId(remoteId) ?? remoteId
    self.serviceUuid = serviceUuid.isEmpty
      ? ""
      : (BleUUID.normalize(serviceUuid) ?? serviceUuid)
    self.characteristicUuid = characteristicUuid.isEmpty
      ? ""
      : (BleUUID.normalize(characteristicUuid) ?? characteristicUuid)
  }
}

/// One scanned advertisement. Binary fields stay `Data` here; `BleChannel`
/// converts them to `FlutterStandardTypedData` when encoding a channel call
/// because this file intentionally imports only Foundation.
struct BleAdvertisement: Equatable {
  let remoteId: String
  let platformName: String?
  let advName: String?
  let connectable: Bool
  let rssi: Int
  let txPowerLevel: Int?
  let manufacturerData: Data?
  let serviceUuids: [String]
  let serviceData: [String: Data]

  init(
    remoteId: String,
    platformName: String? = nil,
    advName: String? = nil,
    connectable: Bool = false,
    rssi: Int = 0,
    txPowerLevel: Int? = nil,
    manufacturerData: Data? = nil,
    serviceUuids: [String] = [],
    serviceData: [String: Data] = [:]
  ) {
    self.remoteId = BleUUID.normalizeRemoteId(remoteId) ?? remoteId
    self.platformName = platformName.flatMap { $0.isEmpty ? nil : $0 }
    self.advName = advName.flatMap { $0.isEmpty ? nil : $0 }
    self.connectable = connectable
    self.rssi = rssi
    self.txPowerLevel = txPowerLevel
    self.manufacturerData = manufacturerData
    self.serviceUuids = serviceUuids.map {
      BleUUID.normalize($0) ?? $0.lowercased()
    }
    var normalizedServiceData: [String: Data] = [:]
    for (uuid, value) in serviceData {
      normalizedServiceData[BleUUID.normalize(uuid) ?? uuid.lowercased()] = value
    }
    self.serviceData = normalizedServiceData
  }

  /// The `advertisement` object of `scanResult`. `manufacturer_data` is the
  /// raw manufacturer bytes; `service_data` values and `manufacturer_data`
  /// are `Data` and must be wrapped in `FlutterStandardTypedData` by the
  /// channel encoder.
  var dictionary: [String: Any] {
    dictionary { $0 }
  }

  /// The `advertisement` object with binary values passed through
  /// `encodeData` (the channel passes `FlutterStandardTypedData(bytes:)`).
  func dictionary(encodeData: (Data) -> Any) -> [String: Any] {
    var payload: [String: Any] = [
      "remote_id": remoteId,
      "connectable": connectable,
      "rssi": rssi,
      "service_uuids": serviceUuids,
      "service_data": serviceData.mapValues(encodeData),
    ]
    if let platformName {
      payload["platform_name"] = platformName
    }
    if let advName {
      payload["adv_name"] = advName
    }
    if let txPowerLevel {
      payload["tx_power_level"] = txPowerLevel
    }
    if let manufacturerData {
      payload["manufacturer_data"] = encodeData(manufacturerData)
    }
    return payload
  }
}

/// One notification entry of the `soundcore/ble/notifications` data plane.
struct BleNotification: Equatable {
  let ref: BleCharacteristicRef
  let value: Data

  init(ref: BleCharacteristicRef, value: Data) {
    self.ref = ref
    self.value = value
  }

  init(
    remoteId: String,
    serviceUuid: String,
    characteristicUuid: String,
    value: Data
  ) {
    self.init(
      ref: BleCharacteristicRef(
        remoteId: remoteId,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid
      ),
      value: value
    )
  }

  var remoteId: String { ref.remoteId }
  var serviceUuid: String { ref.serviceUuid }
  var characteristicUuid: String { ref.characteristicUuid }

  /// Entry shape with the raw `Data` value; the channel replaces `value`
  /// with a `FlutterStandardTypedData` via `entry(encodeValue:)`.
  var dictionary: [String: Any] {
    entry { $0 }
  }

  /// Entry shape with `value` encoded by the caller (for example
  /// `FlutterStandardTypedData(bytes:)`).
  func entry(encodeValue: (Data) -> Any) -> [String: Any] {
    [
      "remote_id": remoteId,
      "service_uuid": serviceUuid,
      "characteristic_uuid": characteristicUuid,
      "value": encodeValue(value),
    ]
  }
}

// MARK: - Method-channel events

/// Native-to-Dart pushes on `soundcore/ble`.
enum BleCentralEvent: Equatable {
  case adapterStateChanged(BleAdapterState)
  case scanStateChanged(isScanning: Bool, scanId: Int)
  case scanResult(scanId: Int, advertisement: BleAdvertisement)
  case connectionStateChanged(
    remoteId: String,
    state: BleConnectionState,
    disconnectCode: Int?,
    disconnectDescription: String?
  )

  var methodName: String {
    switch self {
    case .adapterStateChanged:
      return "adapterStateChanged"
    case .scanStateChanged:
      return "scanStateChanged"
    case .scanResult:
      return "scanResult"
    case .connectionStateChanged:
      return "connectionStateChanged"
    }
  }

  /// Arguments for `FlutterMethodChannel.invokeMethod`. Binary values remain
  /// `Data`; `BleChannel` encodes them as `FlutterStandardTypedData` (or uses
  /// `arguments(encodeData:)` to do so directly).
  var arguments: [String: Any] {
    arguments { $0 }
  }

  /// Arguments with binary values passed through `encodeData`.
  func arguments(encodeData: (Data) -> Any) -> [String: Any] {
    switch self {
    case let .adapterStateChanged(state):
      return ["state": state.rawValue]
    case let .scanStateChanged(isScanning, scanId):
      return [
        "is_scanning": isScanning,
        "scan_id": scanId,
      ]
    case let .scanResult(scanId, advertisement):
      return [
        "scan_id": scanId,
        "advertisement": advertisement.dictionary(encodeData: encodeData),
      ]
    case let .connectionStateChanged(
      remoteId,
      state,
      disconnectCode,
      disconnectDescription
    ):
      var payload: [String: Any] = [
        "remote_id": BleUUID.normalizeRemoteId(remoteId) ?? remoteId,
        "state": state.rawValue,
      ]
      if let disconnectCode {
        payload["disconnect_code"] = disconnectCode
      }
      if let disconnectDescription {
        payload["disconnect_description"] = disconnectDescription
      }
      return payload
    }
  }

  static func connected(remoteId: String) -> BleCentralEvent {
    .connectionStateChanged(
      remoteId: remoteId,
      state: .connected,
      disconnectCode: nil,
      disconnectDescription: nil
    )
  }

  static func disconnected(
    remoteId: String,
    code: Int? = nil,
    description: String? = nil
  ) -> BleCentralEvent {
    .connectionStateChanged(
      remoteId: remoteId,
      state: .disconnected,
      disconnectCode: code,
      disconnectDescription: description
    )
  }
}

// MARK: - Errors and radio failures

/// A failure crossing from `BleCentralService` to `BleChannel`, which maps it
/// to `FlutterError(code:message:details:)`.
struct BleCentralError: Error, Equatable {
  let code: String
  let message: String
  let details: String?

  init(code: String, message: String, details: String? = nil) {
    self.code = code
    self.message = message
    self.details = details
  }

  static let invalidArguments = BleCentralError(
    code: "bad_args",
    message: "invalid arguments",
    details: nil
  )

  static func disconnected(
    operation: String,
    remoteId: String? = nil
  ) -> BleCentralError {
    BleCentralError(
      code: operation,
      message: "device is disconnected",
      details: remoteId
    )
  }

  static func timeout(
    operation: String,
    remoteId: String? = nil
  ) -> BleCentralError {
    BleCentralError(
      code: operation,
      message: "\(operation) timeout",
      details: remoteId
    )
  }

  static func bluetoothOff(
    operation: String,
    remoteId: String? = nil
  ) -> BleCentralError {
    BleCentralError(
      code: operation,
      message: "bluetooth must be turned on",
      details: remoteId
    )
  }
}

/// A CoreBluetooth-side failure reported through `BleRadioEventSink`.
struct BleRadioFailure: Error, Equatable {
  let code: Int?
  let message: String?
  /// Error domain when the failure came from a real CoreBluetooth callback
  /// (for example `CBErrorDomain`). Nil for failures without domain identity.
  let domain: String?

  init(code: Int? = nil, message: String? = nil, domain: String? = nil) {
    self.code = code
    self.message = message
    self.domain = domain
  }
}

/// Link-loss normalisation for failures crossing the radio seam.
///
/// CoreBluetooth GATT callbacks can report a dropped link before
/// `didDisconnectPeripheral` arrives, with an OS-localized description. Dart
/// expects the exact text `device is disconnected` for a lost link, so those
/// errors are normalised by code instead of leaking the localized string.
/// Codes mirror `CBError` (kept as plain integers so this file stays free of
/// CoreBluetooth): `notConnected` (3), `connectionTimeout` (6),
/// `peripheralDisconnected` (7) and `connectionFailed` (10).
enum BleLinkLoss {
  static let notConnectedCode = 3
  static let connectionTimeoutCode = 6
  static let peripheralDisconnectedCode = 7
  static let connectionFailedCode = 10

  /// Exact Dart-visible message for a lost link.
  static let contractMessage = "device is disconnected"

  /// Codes `BleCentralService` normalises even when the failure did not carry
  /// a CoreBluetooth error domain. The other two codes are normalised by
  /// `CoreBluetoothRadio` only, because test doubles use them as arbitrary
  /// non-link error codes.
  private static let serviceNormalizedCodes: Set<Int> = [
    connectionTimeoutCode,
    peripheralDisconnectedCode,
  ]

  static func isLinkLossCode(_ code: Int?) -> Bool {
    guard let code else { return false }
    switch code {
    case notConnectedCode, connectionTimeoutCode,
      peripheralDisconnectedCode, connectionFailedCode:
      return true
    default:
      return false
    }
  }

  /// Returns the contract message for a link-loss code, otherwise `fallback`.
  ///
  /// A failure with an explicit non-CoreBluetooth domain (for example a
  /// `CBATTErrorDomain` code that happens to equal 7) is not a link loss.
  static func serviceMessage(
    code: Int?,
    domain: String? = nil,
    fallback: String?
  ) -> String? {
    if let domain, domain != "CBErrorDomain" {
      return fallback
    }
    if let code, serviceNormalizedCodes.contains(code) {
      return contractMessage
    }
    return fallback
  }
}

// MARK: - Radio seam

/// Callbacks from `CoreBluetoothRadio` (or `FakeRadio`) into the state
/// machine. Every method is invoked on the BLE serial queue.
///
/// Connection callbacks carry the service-supplied `attempt` identifier
/// (the session generation passed to `connect(remoteId:attempt:)`), so a
/// late callback from a cancelled or superseded attempt cannot disturb a
/// newer session. A `nil` attempt means the callback is not tied to a
/// connect request (a restored connection or a legacy fake).
protocol BleRadioEventSink: AnyObject {
  func radioDidUpdateState(_ state: BleAdapterState)
  func radioDidDiscover(_ advertisement: BleAdvertisement)
  func radioDidConnect(remoteId: String, attempt: Int?)
  func radioDidDisconnect(
    remoteId: String,
    attempt: Int?,
    code: Int?,
    description: String?
  )
  func radioDidFailToConnect(
    remoteId: String,
    attempt: Int?,
    code: Int?,
    description: String?
  )
  func radioDidDiscoverServices(
    remoteId: String,
    services: [BleServiceInfo]?,
    error: BleRadioFailure?
  )
  func radioDidUpdateNotificationState(
    _ ref: BleCharacteristicRef,
    isNotifying: Bool,
    error: BleRadioFailure?
  )
  func radioDidWriteValue(_ ref: BleCharacteristicRef, error: BleRadioFailure?)
  func radioDidUpdateValue(_ ref: BleCharacteristicRef, value: Data?)
  func radioIsReadyToSendWriteWithoutResponse(remoteId: String)
}

extension BleRadioEventSink {
  /// Convenience for callbacks that carry no connection attempt identity
  /// (restored connections and fakes that do not model attempts).
  func radioDidConnect(remoteId: String) {
    radioDidConnect(remoteId: remoteId, attempt: nil)
  }

  func radioDidDisconnect(remoteId: String, code: Int?, description: String?) {
    radioDidDisconnect(
      remoteId: remoteId,
      attempt: nil,
      code: code,
      description: description
    )
  }

  func radioDidFailToConnect(remoteId: String, code: Int?, description: String?) {
    radioDidFailToConnect(
      remoteId: remoteId,
      attempt: nil,
      code: code,
      description: description
    )
  }
}

/// Narrow CoreBluetooth seam. `CoreBluetoothRadio` is the production
/// implementation; tests inject a fake so no central manager is created.
protocol BleRadio: AnyObject {
  var eventSink: BleRadioEventSink? { get set }
  var state: BleAdapterState { get }
  func startScan(allowDuplicates: Bool)
  func stopScan()
  @discardableResult func connect(remoteId: String) -> Bool
  /// Starts a connection attempt tagged with `attempt`, which the radio
  /// echoes on every connection callback for that attempt.
  @discardableResult func connect(remoteId: String, attempt: Int) -> Bool
  func cancelConnection(remoteId: String)
  func discoverServices(remoteId: String)
  func setNotify(_ ref: BleCharacteristicRef, enabled: Bool)
  func write(_ ref: BleCharacteristicRef, value: Data, withoutResponse: Bool)
  func maximumWriteLength(remoteId: String, withoutResponse: Bool) -> Int
  func canSendWriteWithoutResponse(remoteId: String) -> Bool
  func systemConnectedRemoteIds(serviceUuid: String) -> [String]
}

extension BleRadio {
  /// Default for fakes that do not model attempt identity: forward to the
  /// original connect seam.
  @discardableResult
  func connect(remoteId: String, attempt: Int) -> Bool {
    connect(remoteId: remoteId)
  }
}
