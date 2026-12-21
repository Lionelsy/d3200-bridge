import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

/// Account-scoped `soundcore/keychain` behavior: default `api-key` preserves
/// the two legacy-service migrations, explicit `profile.<id>` accounts touch
/// only that item, and `exists` reports presence without revealing the secret.
final class AsrKeychainChannelTests: XCTestCase {
  // MARK: - In-memory Keychain and messenger

  private final class FakeKeychain {
    private(set) var items: [String: Data] = [:]
    private(set) var deleted: [String] = []
    private(set) var added: [String] = []
    private(set) var updated: [String] = []
    private(set) var copyRequests: [
      (service: String, account: String, returnData: Bool)
    ] = []

    private func key(_ service: String, _ account: String) -> String {
      "\(service)|\(account)"
    }

    func value(service: String, account: String) -> String? {
      items[key(service, account)].flatMap { String(data: $0, encoding: .utf8) }
    }

    func seed(service: String, account: String = "api-key", value: String) {
      items[key(service, account)] = Data(value.utf8)
    }

    func operations() -> AsrKeychainChannel.Operations {
      AsrKeychainChannel.Operations(
        copyMatching: { [weak self] query, returnData in
          guard let self else { return (errSecInternalError, nil) }
          let service = query[kSecAttrService as String] as? String ?? ""
          let account = query[kSecAttrAccount as String] as? String ?? ""
          self.copyRequests.append((service, account, returnData))
          guard let data = self.items[self.key(service, account)] else {
            return (errSecItemNotFound, nil)
          }
          return (errSecSuccess, returnData ? data : nil)
        },
        add: { [weak self] query in
          guard let self else { return errSecInternalError }
          let service = query[kSecAttrService as String] as? String ?? ""
          let account = query[kSecAttrAccount as String] as? String ?? ""
          let composite = self.key(service, account)
          if self.items[composite] != nil { return errSecDuplicateItem }
          self.items[composite] = query[kSecValueData as String] as? Data ?? Data()
          self.added.append(composite)
          return errSecSuccess
        },
        update: { [weak self] query, attributes in
          guard let self else { return errSecInternalError }
          let service = query[kSecAttrService as String] as? String ?? ""
          let account = query[kSecAttrAccount as String] as? String ?? ""
          let composite = self.key(service, account)
          guard self.items[composite] != nil else { return errSecItemNotFound }
          self.items[composite] = attributes[kSecValueData as String] as? Data ?? Data()
          self.updated.append(composite)
          return errSecSuccess
        },
        delete: { [weak self] query in
          guard let self else { return errSecInternalError }
          let service = query[kSecAttrService as String] as? String ?? ""
          let account = query[kSecAttrAccount as String] as? String ?? ""
          let composite = self.key(service, account)
          self.deleted.append(composite)
          guard self.items.removeValue(forKey: composite) != nil else {
            return errSecItemNotFound
          }
          return errSecSuccess
        }
      )
    }
  }

  private final class RecordingMessenger: NSObject, FlutterBinaryMessenger {
    enum Reply {
      case success(Any?)
      case failure(FlutterError)
      case noReply
    }

    private let codec: FlutterMethodCodec =
      FlutterStandardMethodCodec.sharedInstance()
    private var handler: FlutterBinaryMessageHandler?

    func send(onChannel channel: String, message: Data?) {}
    func send(
      onChannel channel: String,
      message: Data?,
      binaryReply callback: FlutterBinaryReply?
    ) {
      callback?(codec.encodeSuccessEnvelope(nil))
    }
    func setMessageHandlerOnChannel(
      _ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?
    ) -> FlutterBinaryMessengerConnection {
      self.handler = handler
      return FlutterBinaryMessengerConnection(1)
    }
    func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}

    func invoke(_ method: String, arguments: Any? = nil) -> Reply {
      guard let handler else { return .noReply }
      var outcome: Reply = .noReply
      let message = codec.encode(
        FlutterMethodCall(methodName: method, arguments: arguments)
      )
      let codec = self.codec
      handler(message) { data in
        guard let data else {
          outcome = .noReply
          return
        }
        let decoded = codec.decodeEnvelope(data)
        if let error = decoded as? FlutterError {
          outcome = .failure(error)
        } else {
          outcome = .success(decoded)
        }
      }
      let deadline = Date().addingTimeInterval(2)
      while case .noReply = outcome, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
      }
      return outcome
    }
  }

  private var installedChannels: [AsrKeychainChannel] = []

  override func tearDown() {
    installedChannels.removeAll()
    super.tearDown()
  }

  private func makeChannel(_ keychain: FakeKeychain) -> RecordingMessenger {
    let messenger = RecordingMessenger()
    let channel = AsrKeychainChannel(
      operations: keychain.operations(),
      replyScheduler: { $0() }
    )
    channel.install(messenger: messenger)
    installedChannels.append(channel)
    return messenger
  }

  // MARK: - Pure query/account contracts

  func testQueryUsesRequestedAccountAndPinsDataProtectionKeychain() {
    let query = AsrKeychainChannel.query(
      service: AsrKeychainChannel.service,
      account: "profile.p_abc123"
    )
    XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
    XCTAssertEqual(
      query[kSecAttrService as String] as? String,
      AsrKeychainChannel.service
    )
    XCTAssertEqual(query[kSecAttrAccount as String] as? String, "profile.p_abc123")
    XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
  }

  func testQueryDefaultAccountRemainsLegacyApiKey() {
    XCTAssertEqual(AsrKeychainChannel.defaultAccount, "api-key")
    XCTAssertEqual(AsrKeychainChannel.account, "api-key")
    let query = AsrKeychainChannel.query(service: AsrKeychainChannel.service)
    XCTAssertEqual(query[kSecAttrAccount as String] as? String, "api-key")
  }

  func testResolveAccountDistinguishesMissingAndExplicitAccount() {
    let missing = AsrKeychainChannel.resolveAccount(nil)
    XCTAssertEqual(missing?.account, "api-key")
    XCTAssertEqual(missing?.usesLegacyMigration, true)

    let explicit = AsrKeychainChannel.resolveAccount(["account": "profile.p_x"])
    XCTAssertEqual(explicit?.account, "profile.p_x")
    XCTAssertEqual(explicit?.usesLegacyMigration, false)

    XCTAssertNil(AsrKeychainChannel.resolveAccount(["account": ""]))
    XCTAssertNil(AsrKeychainChannel.resolveAccount(["account": 42]))
    XCTAssertNil(AsrKeychainChannel.resolveAccount("not-a-dict"))
  }

  // MARK: - Default account behavior unchanged

  func testDefaultAccountMigratesLegacyNewestFirst() {
    let keychain = FakeKeychain()
    let oldest = ["com", "anker", "ankerRecorder", "asr"].joined(separator: ".")
    keychain.seed(
      service: "dev.d3200.bridge.asr",
      value: "preview-key"
    )
    keychain.seed(service: oldest, value: "oldest-key")
    let messenger = makeChannel(keychain)

    let reply = messenger.invoke("get")
    guard case .success(let value) = reply else {
      return XCTFail("get must return the migrated secret, got \(reply)")
    }
    XCTAssertEqual(value as? String, "preview-key")
    XCTAssertEqual(
      keychain.value(service: AsrKeychainChannel.service, account: "api-key"),
      "preview-key"
    )
    XCTAssertEqual(
      keychain.value(service: oldest, account: "api-key"),
      "oldest-key",
      "legacy items must not be deleted by a read-migration"
    )
  }

  func testDefaultDeleteRemovesCurrentAndBothLegacyServices() {
    let keychain = FakeKeychain()
    let oldest = ["com", "anker", "ankerRecorder", "asr"].joined(separator: ".")
    keychain.seed(service: AsrKeychainChannel.service, value: "current")
    keychain.seed(service: "dev.d3200.bridge.asr", value: "preview")
    keychain.seed(service: oldest, value: "oldest")
    let messenger = makeChannel(keychain)

    guard case .success = messenger.invoke("delete") else {
      return XCTFail("default delete must succeed")
    }
    XCTAssertNil(
      keychain.value(service: AsrKeychainChannel.service, account: "api-key")
    )
    XCTAssertNil(
      keychain.value(service: "dev.d3200.bridge.asr", account: "api-key")
    )
    XCTAssertNil(keychain.value(service: oldest, account: "api-key"))
  }

  func testDefaultSetWritesApiKeyAccount() {
    let keychain = FakeKeychain()
    let messenger = makeChannel(keychain)

    guard case .success(let written) = messenger.invoke(
      "set",
      arguments: ["value": "sk-default"]
    ) else {
      return XCTFail("default set must succeed")
    }
    XCTAssertEqual(written as? Bool, true)
    XCTAssertEqual(
      keychain.value(service: AsrKeychainChannel.service, account: "api-key"),
      "sk-default"
    )
  }

  // MARK: - Explicit profile account

  func testExplicitAccountGetSetDeleteExistsOnlyTouchThatAccount() {
    let keychain = FakeKeychain()
    let legacy = ["com", "anker", "ankerRecorder", "asr"].joined(separator: ".")
    let oldKey = "dev.d3200.bridge.asr"
    keychain.seed(service: AsrKeychainChannel.service, account: "api-key", value: "legacy-default")
    keychain.seed(service: oldKey, value: "very-old")
    keychain.seed(service: legacy, value: "oldest")
    let messenger = makeChannel(keychain)
    let account = "profile.p_abc123"
    let bundle = "{\"apiKey\":\"sk-profile\"}"

    guard case .success(let existsBefore) = messenger.invoke(
      "exists",
      arguments: ["account": account]
    ) else {
      return XCTFail("exists before write must succeed")
    }
    XCTAssertEqual(existsBefore as? Bool, false)

    guard case .success(let written) = messenger.invoke(
      "set",
      arguments: ["value": bundle, "account": account]
    ) else {
      return XCTFail("profile set must succeed")
    }
    XCTAssertEqual(written as? Bool, true)
    XCTAssertEqual(
      keychain.value(service: AsrKeychainChannel.service, account: account),
      bundle
    )
    XCTAssertEqual(
      keychain.value(service: AsrKeychainChannel.service, account: "api-key"),
      "legacy-default",
      "profile set must not touch the legacy account"
    )

    guard case .success(let existsAfter) = messenger.invoke(
      "exists",
      arguments: ["account": account]
    ) else {
      return XCTFail("exists after write must succeed")
    }
    XCTAssertEqual(existsAfter as? Bool, true)

    guard case .success(let fetched) = messenger.invoke(
      "get",
      arguments: ["account": account]
    ) else {
      return XCTFail("profile get must succeed")
    }
    XCTAssertEqual(fetched as? String, bundle)
    XCTAssertTrue(
      keychain.deleted.isEmpty,
      "get with an explicit account must not delete or migrate legacy items"
    )

    guard case .success = messenger.invoke(
      "delete",
      arguments: ["account": account]
    ) else {
      return XCTFail("profile delete must succeed")
    }
    XCTAssertNil(
      keychain.value(service: AsrKeychainChannel.service, account: account)
    )
    XCTAssertEqual(
      keychain.value(service: AsrKeychainChannel.service, account: "api-key"),
      "legacy-default",
      "profile delete must not remove the legacy account"
    )
    XCTAssertEqual(
      keychain.value(service: oldKey, account: "api-key"),
      "very-old"
    )
    XCTAssertEqual(
      keychain.value(service: legacy, account: "api-key"),
      "oldest"
    )
    XCTAssertEqual(
      keychain.deleted,
      ["\(AsrKeychainChannel.service)|\(account)"],
      "profile delete must touch only its own account"
    )
  }

  func testExplicitAccountGetDoesNotMigrateLegacyWhenMissing() {
    let keychain = FakeKeychain()
    keychain.seed(service: "dev.d3200.bridge.asr", value: "preview-key")
    let messenger = makeChannel(keychain)

    guard case .success(let value) = messenger.invoke(
      "get",
      arguments: ["account": "profile.p_missing"]
    ) else {
      return XCTFail("profile get must succeed with nil")
    }
    XCTAssertNil(value)
    XCTAssertTrue(
      keychain.items.keys.contains("dev.d3200.bridge.asr|api-key")
    )
    XCTAssertFalse(
      keychain.items.keys.contains("\(AsrKeychainChannel.service)|api-key"),
      "explicit account get must not migrate into the legacy account"
    )
  }

  func testExistsOnMissingLegacyDefaultIsFalse() {
    let keychain = FakeKeychain()
    let messenger = makeChannel(keychain)
    guard case .success(let value) = messenger.invoke(
      "exists",
      arguments: ["account": "api-key"]
    ) else {
      return XCTFail("exists must succeed")
    }
    XCTAssertEqual(value as? Bool, false)
    XCTAssertFalse(keychain.copyRequests.isEmpty)
    XCTAssertTrue(
      keychain.copyRequests.allSatisfy { !$0.returnData },
      "exists must request presence only, never the secret data"
    )
  }

  func testExistsDefaultFindsLegacyServiceWithoutMigratingOrReading() {
    let keychain = FakeKeychain()
    keychain.seed(service: "dev.d3200.bridge.asr", value: "preview-key")
    let messenger = makeChannel(keychain)
    guard case .success(let value) = messenger.invoke("exists") else {
      return XCTFail("exists must succeed")
    }
    XCTAssertEqual(value as? Bool, true)
    XCTAssertTrue(keychain.added.isEmpty, "exists must not migrate")
    XCTAssertTrue(
      keychain.copyRequests.allSatisfy { !$0.returnData },
      "exists must not read key data"
    )
  }

  func testExistsExplicitProfileAccountDoesNotQueryLegacyServices() {
    let keychain = FakeKeychain()
    keychain.seed(service: "dev.d3200.bridge.asr", value: "preview-key")
    let messenger = makeChannel(keychain)
    guard case .success(let value) = messenger.invoke(
      "exists",
      arguments: ["account": "profile.p_missing"]
    ) else {
      return XCTFail("exists must succeed")
    }
    XCTAssertEqual(value as? Bool, false)
    XCTAssertEqual(keychain.copyRequests.count, 1)
    XCTAssertEqual(keychain.copyRequests.first?.service, AsrKeychainChannel.service)
    XCTAssertEqual(keychain.copyRequests.first?.account, "profile.p_missing")
    XCTAssertEqual(keychain.copyRequests.first?.returnData, false)
  }
}
