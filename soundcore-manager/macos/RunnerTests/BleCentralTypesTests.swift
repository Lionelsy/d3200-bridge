import Foundation
import XCTest

@testable import Soundcore_Manager

/// Pure wire-contract checks for `BleCentralTypes`: UUID normalization, the
/// CoreBluetooth→Dart state mapping, and every payload shape pushed over
/// `soundcore/ble`. No radio, channel or CoreBluetooth object is created.
final class BleCentralTypesTests: XCTestCase {
  // MARK: - Helpers

  private func assertDictionary(
    _ actual: [String: Any],
    equals expected: [String: Any],
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertEqual(
      actual as NSDictionary,
      expected as NSDictionary,
      file: file,
      line: line
    )
  }

  private let fullUuid = "00007777-0000-1000-8000-00805f9b34fb"
  private let remoteId = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

  // MARK: - UUID normalization

  func testSixteenAndThirtyTwoBitUuidsExpandWithTheBluetoothBaseUuid() {
    XCTAssertEqual(
      BleUUID.normalize("7777"),
      "00007777-0000-1000-8000-00805f9b34fb"
    )
    XCTAssertEqual(
      BleUUID.normalize("180d"),
      "0000180d-0000-1000-8000-00805f9b34fb"
    )
    XCTAssertEqual(
      BleUUID.normalize("0000"),
      "00000000-0000-1000-8000-00805f9b34fb"
    )
    XCTAssertEqual(
      BleUUID.normalize("12345678"),
      "12345678-0000-1000-8000-00805f9b34fb"
    )
    XCTAssertEqual(
      BleUUID.normalize("ABCDEF01"),
      "abcdef01-0000-1000-8000-00805f9b34fb"
    )
  }

  func testFullUuidInputsNormalizeToLowercaseHyphenatedForm() {
    XCTAssertEqual(
      BleUUID.normalize("00007777-0000-1000-8000-00805F9B34FB"),
      fullUuid
    )
    XCTAssertEqual(
      BleUUID.normalize("00007777-0000-1000-8000-00805f9b34fb"),
      fullUuid
    )
    XCTAssertEqual(
      BleUUID.normalize("0000777700001000800000805F9B34FB"),
      fullUuid
    )
    XCTAssertEqual(
      BleUUID.normalize("00007777-0000-1000-8000-00805f9b34fb"),
      fullUuid
    )
  }

  func testEmptyUuidNormalizesToTheZeroUuid() {
    XCTAssertEqual(
      BleUUID.normalize(""),
      "00000000-0000-0000-0000-000000000000"
    )
  }

  func testMalformedUuidsAreRejected() {
    let invalid = [
      "xyz",
      "12",
      "123",
      "12345",
      "0x7777",
      "7777 ",
      " 7777",
      "1234567",
      "00007777-0000-1000-8000-00805f9b34f",
      "00007777-0000-1000-8000-00805f9b34fb0",
      "GGGG",
      "00007777-0000-1000-8000-00805f9b34fz",
      "1234567890123456789012345678901g",
      "12.34",
      "-",
      "----",
    ]
    for input in invalid {
      XCTAssertNil(BleUUID.normalize(input), "must reject \(input)")
    }
  }

  func testUuidAliasesMatchNormalize() {
    for sample in ["7777", "180d", "12345678", fullUuid, ""] {
      let normalized = BleUUID.normalize(sample)
      XCTAssertEqual(BleUUID.expand(sample), normalized, sample)
      XCTAssertEqual(BleUUID.canonicalUuid(sample), normalized, sample)
    }
    XCTAssertNil(BleUUID.expand("nope"))
    XCTAssertNil(BleUUID.canonicalUuid("nope"))
  }

  func testRemoteIdNormalizationIsUppercaseEightFourFourFourTwelve() {
    XCTAssertEqual(
      BleUUID.normalizeRemoteId("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"),
      remoteId
    )
    XCTAssertEqual(
      BleUUID.normalizeRemoteId("AaAaAaAa-bBbB-cCcC-dDdD-eEeEeEeEeEeE"),
      remoteId
    )
    XCTAssertEqual(
      BleUUID.normalizeRemoteId("aaaaaaaabbbbccccddddeeeeeeeeeeee"),
      remoteId
    )
    XCTAssertEqual(
      BleUUID.normalizeRemoteId("AAAAAAAABBBBCCCCDDDDEEEEEEEEEEEE"),
      remoteId
    )
    XCTAssertEqual(BleUUID.normalizeRemoteId(remoteId), remoteId)
  }

  func testMalformedRemoteIdsAreRejected() {
    let invalid = [
      "",
      "7777",
      "12345678",
      "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee",
      "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee0",
      "zzzzzzzz-bbbb-cccc-dddd-eeeeeeeeeeee",
      "aaaaaaaa bbbb cccc dddd eeeeeeeeeeee",
    ]
    for input in invalid {
      XCTAssertNil(BleUUID.normalizeRemoteId(input), "must reject \(input)")
    }
  }

  func testRemoteIdAliasMatchesNormalizeRemoteId() {
    XCTAssertEqual(
      BleUUID.canonicalRemoteId("aaaaaaaabbbbccccddddeeeeeeeeeeee"),
      remoteId
    )
    XCTAssertNil(BleUUID.canonicalRemoteId("7777"))
  }

  // MARK: - Adapter and connection states

  func testManagerStateMappingMatchesTheWireContract() {
    let table: [(BleManagerState, BleAdapterState, Int)] = [
      (.unknown, .unknown, 0),
      (.resetting, .turningOn, 1),
      (.unsupported, .unavailable, 2),
      (.unauthorized, .unauthorized, 3),
      (.poweredOff, .off, 4),
      (.poweredOn, .on, 5),
    ]

    for (managerState, expected, rawValue) in table {
      XCTAssertEqual(managerState.rawValue, rawValue)
      XCTAssertEqual(managerState.adapterState, expected)
      XCTAssertEqual(
        BleAdapterState(managerStateRawValue: rawValue),
        expected,
        "raw value \(rawValue)"
      )
    }
  }

  func testUnknownManagerStateRawValuesFailClosedToUnknown() {
    XCTAssertEqual(BleAdapterState(managerStateRawValue: -1), .unknown)
    XCTAssertEqual(BleAdapterState(managerStateRawValue: 6), .unknown)
    XCTAssertEqual(BleAdapterState(managerStateRawValue: 99), .unknown)
  }

  func testAdapterStateWireRawValues() {
    XCTAssertEqual(BleAdapterState.unknown.rawValue, "unknown")
    XCTAssertEqual(BleAdapterState.unavailable.rawValue, "unavailable")
    XCTAssertEqual(BleAdapterState.unauthorized.rawValue, "unauthorized")
    XCTAssertEqual(BleAdapterState.turningOn.rawValue, "turningOn")
    XCTAssertEqual(BleAdapterState.on.rawValue, "on")
    XCTAssertEqual(BleAdapterState.turningOff.rawValue, "turningOff")
    XCTAssertEqual(BleAdapterState.off.rawValue, "off")
    XCTAssertEqual(BleAdapterState.allCases.count, 7)
  }

  func testConnectionStateWireRawValues() {
    XCTAssertEqual(BleConnectionState.connected.rawValue, "connected")
    XCTAssertEqual(BleConnectionState.disconnected.rawValue, "disconnected")
    XCTAssertNotEqual(BleConnectionState.connected, .disconnected)
  }

  // MARK: - GATT payloads

  func testCharacteristicPropertiesDictionaryShape() {
    let all = BleCharacteristicProperties(
      read: true,
      write: true,
      writeWithoutResponse: true,
      notify: true,
      indicate: true
    )
    assertDictionary(
      all.dictionary,
      equals: [
        "read": true,
        "write": true,
        "write_without_response": true,
        "notify": true,
        "indicate": true,
      ]
    )

    let none = BleCharacteristicProperties()
    assertDictionary(
      none.dictionary,
      equals: [
        "read": false,
        "write": false,
        "write_without_response": false,
        "notify": false,
        "indicate": false,
      ]
    )

    let mixed = BleCharacteristicProperties(
      read: true,
      write: false,
      writeWithoutResponse: true,
      notify: false,
      indicate: true
    )
    assertDictionary(
      mixed.dictionary,
      equals: [
        "read": true,
        "write": false,
        "write_without_response": true,
        "notify": false,
        "indicate": true,
      ]
    )
  }

  func testCharacteristicInfoNormalizesUuidAndEncodesShape() {
    let info = BleCharacteristicInfo(
      uuid: "7777",
      properties: BleCharacteristicProperties(
        read: true,
        write: true,
        writeWithoutResponse: true,
        notify: false,
        indicate: false
      )
    )
    XCTAssertEqual(info.uuid, "00007777-0000-1000-8000-00805f9b34fb")
    assertDictionary(
      info.dictionary,
      equals: [
        "uuid": "00007777-0000-1000-8000-00805f9b34fb",
        "properties": [
          "read": true,
          "write": true,
          "write_without_response": true,
          "notify": false,
          "indicate": false,
        ],
      ]
    )
  }

  func testServiceInfoNormalizesUuidAndEncodesShape() {
    let service = BleServiceInfo(
      uuid: "180D",
      primary: true,
      characteristics: [
        BleCharacteristicInfo(
          uuid: "2A37",
          properties: BleCharacteristicProperties(notify: true)
        ),
        BleCharacteristicInfo(
          uuid: fullUuid.uppercased(),
          properties: BleCharacteristicProperties(write: true)
        ),
      ]
    )
    XCTAssertEqual(service.uuid, "0000180d-0000-1000-8000-00805f9b34fb")
    assertDictionary(
      service.dictionary,
      equals: [
        "uuid": "0000180d-0000-1000-8000-00805f9b34fb",
        "primary": true,
        "characteristics": [
          [
            "uuid": "00002a37-0000-1000-8000-00805f9b34fb",
            "properties": [
              "read": false,
              "write": false,
              "write_without_response": false,
              "notify": true,
              "indicate": false,
            ],
          ],
          [
            "uuid": fullUuid,
            "properties": [
              "read": false,
              "write": true,
              "write_without_response": false,
              "notify": false,
              "indicate": false,
            ],
          ],
        ],
      ]
    )
  }

  func testCharacteristicRefCanonicalizesComponentsForEqualityAndHashing() {
    let compact = BleCharacteristicRef(
      remoteId: "aaaaaaaabbbbccccddddeeeeeeeeeeee",
      serviceUuid: "7777",
      characteristicUuid: "8888"
    )
    let canonical = BleCharacteristicRef(
      remoteId: remoteId,
      serviceUuid: fullUuid,
      characteristicUuid: "00008888-0000-1000-8000-00805F9B34FB"
    )

    XCTAssertEqual(compact.remoteId, remoteId)
    XCTAssertEqual(compact.serviceUuid, fullUuid)
    XCTAssertEqual(
      compact.characteristicUuid,
      "00008888-0000-1000-8000-00805f9b34fb"
    )
    XCTAssertEqual(compact, canonical)
    XCTAssertEqual(Set([compact, canonical]).count, 1)
  }

  func testCharacteristicRefKeepsEmptyUuidComponentsEmpty() {
    let ref = BleCharacteristicRef(
      remoteId: remoteId,
      serviceUuid: "",
      characteristicUuid: ""
    )
    XCTAssertEqual(ref.serviceUuid, "")
    XCTAssertEqual(ref.characteristicUuid, "")
    XCTAssertNotEqual(ref.serviceUuid, BleUUID.normalize(""))
  }

  // MARK: - Advertisements

  func testAdvertisementNormalizesIdentifiersAndOmitsAbsentOptionals() {
    let advertisement = BleAdvertisement(
      remoteId: "aaaaaaaabbbbccccddddeeeeeeeeeeee",
      platformName: "",
      advName: "",
      connectable: false,
      rssi: -80,
      txPowerLevel: nil,
      manufacturerData: nil,
      serviceUuids: ["7777", "0000180d-0000-1000-8000-00805F9B34FB"],
      serviceData: ["180D": Data([0x01, 0x02])]
    )

    XCTAssertEqual(advertisement.remoteId, remoteId)
    XCTAssertNil(advertisement.platformName)
    XCTAssertNil(advertisement.advName)
    XCTAssertEqual(advertisement.serviceUuids, [
      "00007777-0000-1000-8000-00805f9b34fb",
      "0000180d-0000-1000-8000-00805f9b34fb",
    ])
    XCTAssertEqual(advertisement.serviceData.keys.sorted(), [
      "0000180d-0000-1000-8000-00805f9b34fb"
    ])
    XCTAssertEqual(
      advertisement.serviceData["0000180d-0000-1000-8000-00805f9b34fb"],
      Data([0x01, 0x02])
    )

    let payload = advertisement.dictionary
    XCTAssertNil(payload["platform_name"])
    XCTAssertNil(payload["adv_name"])
    XCTAssertNil(payload["tx_power_level"])
    XCTAssertNil(payload["manufacturer_data"])
    assertDictionary(
      payload,
      equals: [
        "remote_id": remoteId,
        "connectable": false,
        "rssi": -80,
        "service_uuids": [
          "00007777-0000-1000-8000-00805f9b34fb",
          "0000180d-0000-1000-8000-00805f9b34fb",
        ],
        "service_data": [
          "0000180d-0000-1000-8000-00805f9b34fb": Data([0x01, 0x02])
        ],
      ]
    )
  }

  func testAdvertisementDictionaryCarriesPresentOptionalFieldsAndEncodesBinaryData() {
    let manufacturer = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
    let serviceBytes = Data([0xAA, 0xBB])
    let advertisement = BleAdvertisement(
      remoteId: remoteId,
      platformName: "soundcore Work",
      advName: "soundcore Work",
      connectable: true,
      rssi: -42,
      txPowerLevel: 4,
      manufacturerData: manufacturer,
      serviceUuids: ["7777"],
      serviceData: ["7777": serviceBytes]
    )

    let encoded = advertisement.dictionary(encodeData: { data in
      ["length": data.count, "hex": data.map { String(format: "%02x", $0) }]
    })

    assertDictionary(
      encoded,
      equals: [
        "remote_id": remoteId,
        "platform_name": "soundcore Work",
        "adv_name": "soundcore Work",
        "connectable": true,
        "rssi": -42,
        "tx_power_level": 4,
        "manufacturer_data": [
          "length": manufacturer.count,
          "hex": ["01", "02", "03", "04", "05", "06"],
        ],
        "service_uuids": ["00007777-0000-1000-8000-00805f9b34fb"],
        "service_data": [
          "00007777-0000-1000-8000-00805f9b34fb": [
            "length": serviceBytes.count,
            "hex": ["aa", "bb"],
          ]
        ],
      ]
    )

    // The unencoded dictionary hands raw bytes to callers that wrap them.
    let raw = advertisement.dictionary
    XCTAssertEqual(raw["manufacturer_data"] as? Data, manufacturer)
    let rawServiceData = raw["service_data"] as? [String: Data]
    XCTAssertEqual(
      rawServiceData?["00007777-0000-1000-8000-00805f9b34fb"],
      serviceBytes
    )
  }

  // MARK: - Notification data plane

  func testNotificationEntryShapeAndEncoding() {
    let bytes = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let notification = BleNotification(
      remoteId: "aaaaaaaabbbbccccddddeeeeeeeeeeee",
      serviceUuid: "7777",
      characteristicUuid: "8888",
      value: bytes
    )

    XCTAssertEqual(notification.remoteId, remoteId)
    XCTAssertEqual(notification.serviceUuid, fullUuid)
    XCTAssertEqual(
      notification.characteristicUuid,
      "00008888-0000-1000-8000-00805f9b34fb"
    )

    let raw = notification.dictionary
    assertDictionary(
      raw,
      equals: [
        "remote_id": remoteId,
        "service_uuid": fullUuid,
        "characteristic_uuid": "00008888-0000-1000-8000-00805f9b34fb",
        "value": bytes,
      ]
    )

    let encoded = notification.entry { data in
      "encoded-\(data.count)"
    }
    assertDictionary(
      encoded,
      equals: [
        "remote_id": remoteId,
        "service_uuid": fullUuid,
        "characteristic_uuid": "00008888-0000-1000-8000-00805f9b34fb",
        "value": "encoded-4",
      ]
    )
  }

  // MARK: - Method-channel events

  func testCentralEventMethodNames() {
    XCTAssertEqual(
      BleCentralEvent.adapterStateChanged(.on).methodName,
      "adapterStateChanged"
    )
    XCTAssertEqual(
      BleCentralEvent.scanStateChanged(isScanning: true, scanId: 1).methodName,
      "scanStateChanged"
    )
    XCTAssertEqual(
      BleCentralEvent.scanResult(scanId: 1, advertisement: BleAdvertisement(remoteId: remoteId))
        .methodName,
      "scanResult"
    )
    XCTAssertEqual(
      BleCentralEvent.connected(remoteId: remoteId).methodName,
      "connectionStateChanged"
    )
  }

  func testAdapterStateChangedArguments() {
    for state in BleAdapterState.allCases {
      assertDictionary(
        BleCentralEvent.adapterStateChanged(state).arguments,
        equals: ["state": state.rawValue]
      )
    }
  }

  func testScanStateChangedArguments() {
    assertDictionary(
      BleCentralEvent.scanStateChanged(isScanning: true, scanId: 7).arguments,
      equals: ["is_scanning": true, "scan_id": 7]
    )
    assertDictionary(
      BleCentralEvent.scanStateChanged(isScanning: false, scanId: 7).arguments,
      equals: ["is_scanning": false, "scan_id": 7]
    )
  }

  func testScanResultArgumentsCarryScanIdAndAdvertisement() {
    let advertisement = BleAdvertisement(
      remoteId: remoteId,
      platformName: "soundcore Work",
      advName: "soundcore Work",
      connectable: true,
      rssi: -55,
      txPowerLevel: 2,
      manufacturerData: Data([0x11, 0x22]),
      serviceUuids: ["7777"],
      serviceData: ["7777": Data([0x33])]
    )
    let event = BleCentralEvent.scanResult(
      scanId: 3,
      advertisement: advertisement
    )

    let raw = event.arguments
    XCTAssertEqual(raw["scan_id"] as? Int, 3)
    let advertisementPayload = raw["advertisement"] as? [String: Any]
    XCTAssertNotNil(advertisementPayload)
    XCTAssertEqual(
      advertisementPayload?["manufacturer_data"] as? Data,
      Data([0x11, 0x22])
    )

    let encoded = event.arguments { data in
      "encoded-\(data.count)"
    }
    assertDictionary(
      encoded,
      equals: [
        "scan_id": 3,
        "advertisement": [
          "remote_id": remoteId,
          "platform_name": "soundcore Work",
          "adv_name": "soundcore Work",
          "connectable": true,
          "rssi": -55,
          "tx_power_level": 2,
          "manufacturer_data": "encoded-2",
          "service_uuids": [fullUuid],
          "service_data": [fullUuid: "encoded-1"],
        ],
      ]
    )
  }

  func testConnectionStateChangedArgumentsOmitAbsentDisconnectFields() {
    let connected = BleCentralEvent.connected(remoteId: remoteId.lowercased())
    assertDictionary(
      connected.arguments,
      equals: [
        "remote_id": remoteId,
        "state": "connected",
      ]
    )
    let connectedArguments = connected.arguments
    XCTAssertNil(connectedArguments["disconnect_code"])
    XCTAssertNil(connectedArguments["disconnect_description"])

    let bareDisconnected = BleCentralEvent.disconnected(remoteId: remoteId)
    assertDictionary(
      bareDisconnected.arguments,
      equals: [
        "remote_id": remoteId,
        "state": "disconnected",
      ]
    )
    let bareArguments = bareDisconnected.arguments
    XCTAssertNil(bareArguments["disconnect_code"])
    XCTAssertNil(bareArguments["disconnect_description"])

    let coded = BleCentralEvent.disconnected(
      remoteId: remoteId,
      code: 7,
      description: "connection timed out"
    )
    assertDictionary(
      coded.arguments,
      equals: [
        "remote_id": remoteId,
        "state": "disconnected",
        "disconnect_code": 7,
        "disconnect_description": "connection timed out",
      ]
    )
  }

  func testConnectionStateChangedArgumentsNormalizeInputRemoteId() {
    let event = BleCentralEvent.connectionStateChanged(
      remoteId: "aaaaaaaabbbbccccddddeeeeeeeeeeee",
      state: .connected,
      disconnectCode: nil,
      disconnectDescription: nil
    )
    assertDictionary(
      event.arguments,
      equals: ["remote_id": remoteId, "state": "connected"]
    )
  }

  // MARK: - Errors and results

  func testErrorFactoriesUseTheContractCodesAndMessages() {
    XCTAssertEqual(BleCentralError.invalidArguments.code, "bad_args")
    XCTAssertEqual(BleCentralError.invalidArguments.message, "invalid arguments")
    XCTAssertNil(BleCentralError.invalidArguments.details)

    let disconnected = BleCentralError.disconnected(
      operation: "writeCharacteristic",
      remoteId: remoteId
    )
    XCTAssertEqual(disconnected.code, "writeCharacteristic")
    XCTAssertEqual(disconnected.message, "device is disconnected")
    XCTAssertEqual(disconnected.details, remoteId)

    let timeout = BleCentralError.timeout(
      operation: "discoverServices",
      remoteId: remoteId
    )
    XCTAssertEqual(timeout.code, "discoverServices")
    XCTAssertTrue(timeout.message.contains("timeout"))
    XCTAssertEqual(timeout.details, remoteId)

    let bluetoothOff = BleCentralError.bluetoothOff(
      operation: "startScan",
      remoteId: remoteId
    )
    XCTAssertEqual(bluetoothOff.code, "startScan")
    XCTAssertTrue(bluetoothOff.message.contains("bluetooth must be turned on"))
    XCTAssertEqual(bluetoothOff.details, remoteId)

    let custom = BleCentralError(code: "connect", message: "Peripheral not found")
    XCTAssertNil(custom.details)
  }

  func testRadioFailureEquality() {
    XCTAssertEqual(BleRadioFailure(), BleRadioFailure(code: nil, message: nil))
    XCTAssertEqual(
      BleRadioFailure(code: 7, message: "gone"),
      BleRadioFailure(code: 7, message: "gone")
    )
    XCTAssertNotEqual(
      BleRadioFailure(code: 7, message: "gone"),
      BleRadioFailure(code: 8, message: "gone")
    )
    XCTAssertNotEqual(
      BleRadioFailure(code: 7, message: "gone"),
      BleRadioFailure(code: 7, message: "other")
    )
  }

  func testDiscoveredServicesDictionaryShape() {
    let discovered = BleDiscoveredServices(
      remoteId: remoteId,
      mtu: 185,
      services: [
        BleServiceInfo(
          uuid: "7777",
          primary: true,
          characteristics: [
            BleCharacteristicInfo(
              uuid: "8888",
              properties: BleCharacteristicProperties(
                write: true,
                writeWithoutResponse: true
              )
            )
          ]
        )
      ]
    )

    assertDictionary(
      discovered.dictionary,
      equals: [
        "remote_id": remoteId,
        "mtu": 185,
        "services": [
          [
            "uuid": fullUuid,
            "primary": true,
            "characteristics": [
              [
                "uuid": "00008888-0000-1000-8000-00805f9b34fb",
                "properties": [
                  "read": false,
                  "write": true,
                  "write_without_response": true,
                  "notify": false,
                  "indicate": false,
                ],
              ]
            ],
          ]
        ],
      ]
    )

    let empty = BleDiscoveredServices(
      remoteId: remoteId,
      mtu: 0,
      services: []
    )
    assertDictionary(
      empty.dictionary,
      equals: ["remote_id": remoteId, "mtu": 0, "services": []]
    )
  }

  func testSystemDevicesPayloadListsOnlyRemoteIds() {
    let payload = BleCentralService.systemDevicesPayload([
      "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
      "11111111-2222-3333-4444-555555555555",
    ])
    assertDictionary(
      payload,
      equals: [
        "devices": [
          ["remote_id": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"],
          ["remote_id": "11111111-2222-3333-4444-555555555555"],
        ]
      ]
    )

    assertDictionary(
      BleCentralService.systemDevicesPayload([]),
      equals: ["devices": []]
    )
  }

  // MARK: - CoreBluetoothRadio pure helpers (no CoreBluetooth objects)

  func testCoreBluetoothRadioNormalizesLinkLossFailuresToTheContractMessage() {
    let localized = "The specified device has disconnected from us."
    for code in [3, 6, 7, 10] {
      let error = NSError(
        domain: "CBErrorDomain",
        code: code,
        userInfo: [NSLocalizedDescriptionKey: localized]
      )
      let failure = CoreBluetoothRadio.failure(from: error)
      XCTAssertEqual(failure.code, code)
      XCTAssertEqual(
        failure.message,
        "device is disconnected",
        "CBError \(code) must report the exact disconnect contract text"
      )
    }

    let att = NSError(
      domain: "CBATTErrorDomain",
      code: 14,
      userInfo: [NSLocalizedDescriptionKey: "Unlikely error"]
    )
    let attFailure = CoreBluetoothRadio.failure(from: att)
    XCTAssertEqual(attFailure.code, 14)
    XCTAssertEqual(attFailure.message, "Unlikely error")

    let nonLinkCb = NSError(
      domain: "CBErrorDomain",
      code: 4,
      userInfo: [NSLocalizedDescriptionKey: "Out of space"]
    )
    XCTAssertEqual(
      CoreBluetoothRadio.failure(from: nonLinkCb).message,
      "Out of space"
    )

    let otherDomain = NSError(
      domain: "NSCocoaErrorDomain",
      code: 7,
      userInfo: [NSLocalizedDescriptionKey: "File error"]
    )
    XCTAssertEqual(
      CoreBluetoothRadio.failure(from: otherDomain).message,
      "File error"
    )
  }

  func testCoreBluetoothRadioDecodesAdvertisementsFromPlainDictionaries() {
    let manufacturer = Data([0x34, 0x12, 0xAA, 0xBB])
    let decoded = CoreBluetoothRadio.decodeAdvertisement(
      remoteId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
      platformName: "soundcore Work",
      advertisementData: [
        "kCBAdvDataLocalName": "soundcore Work",
        "kCBAdvDataIsConnectable": NSNumber(value: true),
        "kCBAdvDataTxPowerLevel": NSNumber(value: 7),
        "kCBAdvDataManufacturerData": manufacturer,
        "kCBAdvDataServiceUUIDs": [
          "7777",
          "020CF5DA00001000800000805F9B34FB",
        ],
        "kCBAdvDataServiceData": ["ABCDEF01": Data([0x01, 0x02])],
      ],
      rssi: -55
    )

    XCTAssertEqual(decoded.remoteId, remoteId)
    XCTAssertEqual(decoded.platformName, "soundcore Work")
    XCTAssertEqual(decoded.advName, "soundcore Work")
    XCTAssertTrue(decoded.connectable)
    XCTAssertEqual(decoded.txPowerLevel, 7)
    XCTAssertEqual(decoded.rssi, -55)
    XCTAssertEqual(decoded.manufacturerData, manufacturer)
    XCTAssertEqual(decoded.serviceUuids, [
      fullUuid,
      "020cf5da-0000-1000-8000-00805f9b34fb",
    ])
    XCTAssertEqual(decoded.serviceData, [
      "abcdef01-0000-1000-8000-00805f9b34fb": Data([0x01, 0x02])
    ])

    let minimal = CoreBluetoothRadio.decodeAdvertisement(
      remoteId: remoteId,
      platformName: nil,
      advertisementData: [:],
      rssi: -80
    )
    XCTAssertNil(minimal.platformName)
    XCTAssertNil(minimal.advName)
    XCTAssertFalse(minimal.connectable)
    XCTAssertNil(minimal.txPowerLevel)
    XCTAssertNil(minimal.manufacturerData)
    XCTAssertTrue(minimal.serviceUuids.isEmpty)
    XCTAssertTrue(minimal.serviceData.isEmpty)
    XCTAssertEqual(minimal.rssi, -80)
  }

  func testCoreBluetoothRadioBuildsServiceInfosFromPlainDiscoveryInputs() {
    let writeProperties = BleCharacteristicProperties(
      write: true,
      writeWithoutResponse: true
    )
    let notifyProperties = BleCharacteristicProperties(notify: true)
    let infos = CoreBluetoothRadio.makeServiceInfos([
      CoreBluetoothRadio.DiscoveredServiceInput(
        uuid: "7777",
        primary: true,
        characteristics: [
          CoreBluetoothRadio.DiscoveredCharacteristicInput(
            uuid: "8888",
            properties: writeProperties
          ),
          CoreBluetoothRadio.DiscoveredCharacteristicInput(
            uuid: "00009999-0000-1000-8000-00805F9B34FB",
            properties: notifyProperties
          ),
        ]
      ),
      CoreBluetoothRadio.DiscoveredServiceInput(
        uuid: "020cf5da00001000800000805f9b34fb",
        primary: false,
        characteristics: []
      ),
    ])

    XCTAssertEqual(infos, [
      BleServiceInfo(
        uuid: fullUuid,
        primary: true,
        characteristics: [
          BleCharacteristicInfo(uuid: "8888", properties: writeProperties),
          BleCharacteristicInfo(
            uuid: "00009999-0000-1000-8000-00805f9b34fb",
            properties: notifyProperties
          ),
        ]
      ),
      BleServiceInfo(
        uuid: "020cf5da-0000-1000-8000-00805f9b34fb",
        primary: false,
        characteristics: []
      ),
    ])
  }

  func testCoreBluetoothRadioConnectCancelLateConnectThenDeferredReconnect() {
    // idle -> connecting(1)
    let started = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.PeerLink(),
      event: .connect(attempt: 1)
    )
    XCTAssertEqual(
      started,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 1),
        actions: [.connectPeripheral]
      )
    )

    // connecting(1) -> cancelling; a second connect waits for the terminal
    // callback instead of racing CoreBluetooth.
    let cancelled = CoreBluetoothRadio.transition(
      link: started.link!,
      event: .cancelConnection
    )
    XCTAssertEqual(
      cancelled,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .cancelling, attempt: 1),
        actions: [.cancelPeripheral]
      )
    )
    let deferred = CoreBluetoothRadio.transition(
      link: cancelled.link!,
      event: .connect(attempt: 2)
    )
    XCTAssertEqual(
      deferred,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(
          phase: .cancelling,
          attempt: 1,
          pendingReconnect: 2
        ),
        actions: []
      )
    )

    // A didConnect that races the cancel is re-cancelled and still published
    // for the attempt that completed.
    let lateConnect = CoreBluetoothRadio.transition(
      link: deferred.link!,
      event: .didConnect
    )
    XCTAssertEqual(
      lateConnect,
      CoreBluetoothRadio.PeerLinkTransition(
        link: deferred.link,
        actions: [.cancelPeripheral, .publishConnected(attempt: 1)]
      )
    )

    // The old attempt's terminal callback is swallowed and starts attempt 2.
    for event in [CoreBluetoothRadio.PeerLinkEvent.didDisconnect, .didFailToConnect] {
      let terminal = CoreBluetoothRadio.transition(
        link: lateConnect.link!,
        event: event
      )
      XCTAssertEqual(
        terminal,
        CoreBluetoothRadio.PeerLinkTransition(
          link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 2),
          actions: [.connectPeripheral]
        ),
        "event \(event)"
      )
    }

    // Once attempt 2 connects, its connected callback carries attempt 2.
    let connected = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 2),
      event: .didConnect
    )
    XCTAssertEqual(
      connected,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .connected, attempt: 2),
        actions: [.publishConnected(attempt: 2)]
      )
    )
  }

  func testCoreBluetoothRadioCancelThenConnectAndCancelDeferredAttempt() {
    let connecting = CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 5)
    let deferred = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.transition(
        link: connecting,
        event: .cancelConnection
      ).link!,
      event: .connect(attempt: 6)
    )
    XCTAssertEqual(
      deferred.link,
      CoreBluetoothRadio.PeerLink(
        phase: .cancelling,
        attempt: 5,
        pendingReconnect: 6
      )
    )

    // Cancelling the deferred attempt before it reaches CoreBluetooth keeps
    // one terminal callback owed for attempt 6.
    let cancelDeferred = CoreBluetoothRadio.transition(
      link: deferred.link!,
      event: .cancelConnection
    )
    XCTAssertEqual(
      cancelDeferred,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(
          phase: .cancelling,
          attempt: 5,
          cancelledPending: 6
        ),
        actions: [.cancelPeripheral]
      )
    )
    let terminal = CoreBluetoothRadio.transition(
      link: cancelDeferred.link!,
      event: .didFailToConnect
    )
    XCTAssertEqual(
      terminal,
      CoreBluetoothRadio.PeerLinkTransition(
        link: nil,
        actions: [.emitFailToConnect(attempt: 6)]
      )
    )

    // A fresh connect while a deferred attempt was cancelled supersedes it.
    let superseded = CoreBluetoothRadio.transition(
      link: cancelDeferred.link!,
      event: .connect(attempt: 7)
    )
    XCTAssertEqual(
      superseded,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(
          phase: .cancelling,
          attempt: 5,
          pendingReconnect: 7
        ),
        actions: []
      )
    )
  }

  func testCoreBluetoothRadioConnectedReplacementAndTerminalOwnership() {
    let connected = CoreBluetoothRadio.PeerLink(phase: .connected, attempt: 10)
    let duplicate = CoreBluetoothRadio.transition(
      link: connected,
      event: .connect(attempt: 10)
    )
    XCTAssertEqual(
      duplicate,
      CoreBluetoothRadio.PeerLinkTransition(link: connected, actions: [])
    )

    let replacement = CoreBluetoothRadio.transition(
      link: connected,
      event: .connect(attempt: 11)
    )
    XCTAssertEqual(
      replacement,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(
          phase: .cancelling,
          attempt: 10,
          pendingReconnect: 11
        ),
        actions: [.cancelPeripheral]
      )
    )
    let promoted = CoreBluetoothRadio.transition(
      link: replacement.link!,
      event: .didDisconnect
    )
    XCTAssertEqual(
      promoted,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 11),
        actions: [.connectPeripheral]
      )
    )

    let failed = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 12),
      event: .didFailToConnect
    )
    XCTAssertEqual(
      failed,
      CoreBluetoothRadio.PeerLinkTransition(
        link: nil,
        actions: [.emitFailToConnect(attempt: 12)]
      )
    )
    let disconnected = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.PeerLink(phase: .connected, attempt: 13),
      event: .didDisconnect
    )
    XCTAssertEqual(
      disconnected,
      CoreBluetoothRadio.PeerLinkTransition(
        link: nil,
        actions: [.emitDisconnected(attempt: 13)]
      )
    )
    let idleTerminal = CoreBluetoothRadio.transition(
      link: CoreBluetoothRadio.PeerLink(),
      event: .didDisconnect
    )
    XCTAssertEqual(
      idleTerminal,
      CoreBluetoothRadio.PeerLinkTransition(
        link: nil,
        actions: [.emitDisconnected(attempt: nil)]
      )
    )
  }

  func testCoreBluetoothRadioCancellingExitsImmediatelyWhenPeripheralDisconnectedAndSettlesOnTimeout() {
    let cancelling = CoreBluetoothRadio.PeerLink(phase: .cancelling, attempt: 20)

    // When CoreBluetooth already reports peripheral.state == .disconnected,
    // connect() exits .cancelling immediately instead of deferring forever.
    let immediateReconnect = CoreBluetoothRadio.transition(
      link: cancelling,
      event: .connect(attempt: 21),
      peripheralDisconnected: true
    )
    XCTAssertEqual(
      immediateReconnect,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 21),
        actions: [.connectPeripheral]
      )
    )

    // Bounded cancel-settle timeout settles a wedged .cancelling with no
    // pending reconnect into disconnected.
    let settledDisconnect = CoreBluetoothRadio.transition(
      link: cancelling,
      event: .cancelSettleTimeout
    )
    XCTAssertEqual(
      settledDisconnect,
      CoreBluetoothRadio.PeerLinkTransition(
        link: nil,
        actions: [.emitDisconnected(attempt: 20)]
      )
    )

    // Cancel-settle timeout with a deferred reconnect promotes it to connecting.
    let cancellingWithReconnect = CoreBluetoothRadio.PeerLink(
      phase: .cancelling,
      attempt: 20,
      pendingReconnect: 22
    )
    let settledReconnect = CoreBluetoothRadio.transition(
      link: cancellingWithReconnect,
      event: .cancelSettleTimeout
    )
    XCTAssertEqual(
      settledReconnect,
      CoreBluetoothRadio.PeerLinkTransition(
        link: CoreBluetoothRadio.PeerLink(phase: .connecting, attempt: 22),
        actions: [.connectPeripheral]
      )
    )

    // Cancel-settle timeout is a no-op outside .cancelling.
    let connected = CoreBluetoothRadio.PeerLink(phase: .connected, attempt: 22)
    XCTAssertEqual(
      CoreBluetoothRadio.transition(link: connected, event: .cancelSettleTimeout),
      CoreBluetoothRadio.PeerLinkTransition(link: connected, actions: [])
    )
  }

  func testCoreBluetoothRadioIdentityFilterRejectsStalePeripheralCallbacks() {
    final class FakePeripheral {}
    let current = FakePeripheral()
    let stale = FakePeripheral()
    XCTAssertTrue(
      CoreBluetoothRadio.isCurrentPeer(current, callback: current)
    )
    XCTAssertFalse(
      CoreBluetoothRadio.isCurrentPeer(current, callback: stale),
      "a callback from an old peripheral instance must be ignored"
    )
    XCTAssertFalse(
      CoreBluetoothRadio.isCurrentPeer(nil, callback: stale),
      "a callback after the peer was dropped must be ignored"
    )

    // A duplicate terminal callback after the first terminal dropped the
    // peer sees no tracked instance and is ignored.
    var knownPeers: [String: FakePeripheral] = [
      "peer-id": current
    ]
    if CoreBluetoothRadio.isCurrentPeer(
      knownPeers["peer-id"],
      callback: current
    ) {
      knownPeers.removeValue(forKey: "peer-id")
    }
    XCTAssertFalse(
      CoreBluetoothRadio.isCurrentPeer(
        knownPeers["peer-id"],
        callback: current
      ),
      "a second terminal callback for the dropped peer must be ignored"
    )
  }

  func testCoreBluetoothRadioServiceDiscoveryAggregatesOutOfOrderCallbacks() {
    var discovery = CoreBluetoothRadio.ServiceDiscoveryAccumulator<
      Int, String, String
    >(
      orderedServices: ["service-a", "service-b"],
      key: { $0 == "service-a" ? 1 : 2 }
    )
    XCTAssertEqual(discovery.orderedKeys, [1, 2])
    XCTAssertEqual(discovery.pendingKeys, [1, 2])
    XCTAssertFalse(discovery.isComplete)

    // Out-of-order callback: service-b completes first.
    XCTAssertTrue(discovery.record(["char-b1", "char-b2"], for: 2))
    XCTAssertEqual(discovery.pendingKeys, [1])
    XCTAssertFalse(discovery.isComplete)
    XCTAssertEqual(discovery.characteristicsByKey[2], ["char-b1", "char-b2"])

    // Duplicate and unknown service callbacks are ignored without losing
    // the already stored tree.
    XCTAssertFalse(discovery.record(["stale"], for: 2))
    XCTAssertEqual(discovery.characteristicsByKey[2], ["char-b1", "char-b2"])
    XCTAssertFalse(discovery.record(["unknown"], for: 3))
    XCTAssertEqual(discovery.pendingKeys, [1])

    XCTAssertTrue(discovery.record(["char-a1"], for: 1))
    XCTAssertTrue(discovery.isComplete)
    XCTAssertEqual(discovery.orderedServices, ["service-a", "service-b"])
    XCTAssertEqual(discovery.orderedKeys, [1, 2])
    XCTAssertEqual(discovery.characteristicsByKey[1], ["char-a1"])
    XCTAssertEqual(discovery.characteristicsByKey[2], ["char-b1", "char-b2"])

    let empty = CoreBluetoothRadio.ServiceDiscoveryAccumulator<
      Int, String, String
    >(orderedServices: [], key: { _ in 0 })
    XCTAssertTrue(empty.isComplete)
    XCTAssertTrue(empty.orderedServices.isEmpty)
  }

  func testCoreBluetoothRadioRestoredPeerActionsNeverAutoReconnectIdlePeers() {
    let idleId = "11111111-2222-3333-4444-555555555555"
    let actions = CoreBluetoothRadio.restoredActions(for: [
      CoreBluetoothRadio.RestoredPeerState(remoteId: remoteId, isConnected: true),
      CoreBluetoothRadio.RestoredPeerState(remoteId: idleId, isConnected: false),
    ])
    XCTAssertEqual(actions, [
      CoreBluetoothRadio.RestoredPeerAction.publishConnected(remoteId: remoteId),
      CoreBluetoothRadio.RestoredPeerAction.retainIdle(remoteId: idleId),
    ])
  }
}
