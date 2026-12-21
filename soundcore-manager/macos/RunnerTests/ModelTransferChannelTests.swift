import FlutterMacOS
import Foundation
import XCTest
@testable import Soundcore_Manager

/// `soundcore/modelTransfer` behavior: volume capacity reads, the pure system
/// proxy parser, activity-token lifecycle and the method-channel argument and
/// error contract.
///
/// The channel is exercised through a recording messenger and injected
/// operations, so nothing here downloads, opens a socket or writes files.
final class ModelTransferChannelTests: XCTestCase {
  // MARK: - Fixtures

  private final class FakeActivityToken: NSObject {}

  private final class FakeBackend {
    var diskResult: Result<Int64, Error> = .success(1_000_000_000)
    private(set) var diskRequests: [String] = []
    var rawProxy: [String: Any]?
    private(set) var beginRequests: [
      (options: ProcessInfo.ActivityOptions, reason: String)
    ] = []
    private(set) var issuedTokens: [NSObjectProtocol] = []
    private(set) var endedTokens: [NSObjectProtocol] = []

    func operations() -> ModelTransferChannel.Operations {
      ModelTransferChannel.Operations(
        availableDiskBytes: { [weak self] path in
          guard let self else { throw ModelTransferDiskError.invalidPath }
          self.diskRequests.append(path)
          return try self.diskResult.get()
        },
        rawProxySettings: { [weak self] in self?.rawProxy },
        beginActivity: { [weak self] options, reason in
          guard let self else { return FakeActivityToken() }
          self.beginRequests.append((options: options, reason: reason))
          let token = FakeActivityToken()
          self.issuedTokens.append(token)
          return token
        },
        endActivity: { [weak self] token in
          self?.endedTokens.append(token)
        }
      )
    }
  }

  private final class RecordingMessenger: NSObject, FlutterBinaryMessenger {
    enum Reply {
      case success(Any?)
      case failure(FlutterError)
      case notImplemented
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
        guard let data, !data.isEmpty else {
          outcome = .notImplemented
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

  private var installedChannels: [ModelTransferChannel] = []

  override func tearDown() {
    installedChannels.removeAll()
    super.tearDown()
  }

  private func makeChannel(_ backend: FakeBackend) -> RecordingMessenger {
    let messenger = RecordingMessenger()
    let channel = ModelTransferChannel(operations: backend.operations())
    channel.install(messenger: messenger)
    installedChannels.append(channel)
    return messenger
  }

  private func assertFlutterError(
    _ reply: RecordingMessenger.Reply,
    code: String,
    messageContains: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard case .failure(let error) = reply else {
      XCTFail(
        "expected FlutterError \(code), got \(reply)",
        file: file,
        line: line
      )
      return
    }
    XCTAssertEqual(error.code, code, file: file, line: line)
    if let messageContains {
      XCTAssertTrue(
        error.message?.contains(messageContains) ?? false,
        "expected message to contain \(messageContains), got \(error.message ?? "nil")",
        file: file,
        line: line
      )
    }
  }

  private func assertSuccessNil(
    _ reply: RecordingMessenger.Reply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard case .success(let value) = reply else {
      XCTFail("expected a nil reply, got \(reply)", file: file, line: line)
      return
    }
    XCTAssertTrue(
      value == nil || value is NSNull,
      "expected a nil result, got \(String(describing: value))",
      file: file,
      line: line
    )
  }

  // MARK: - Wiring

  func testChannelNameMatchesTheDartContract() {
    XCTAssertEqual(ModelTransferChannel.channelName, "soundcore/modelTransfer")
  }

  func testMainWindowInstallsTheChannelBeforeTheEngineRuns() throws {
    let windowURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // RunnerTests
      .deletingLastPathComponent() // macos
      .appendingPathComponent("Runner/MainFlutterWindow.swift")
    let source = try String(contentsOf: windowURL, encoding: .utf8)
    XCTAssertTrue(
      source.contains(
        "private let modelTransferChannel = ModelTransferChannel()"
      ),
      "MainFlutterWindow must retain the channel as a stored property"
    )
    let installToken = "modelTransferChannel.install(messenger: messenger)"
    XCTAssertEqual(
      source.components(separatedBy: installToken).count - 1,
      1,
      "MainFlutterWindow must install the model-transfer channel once"
    )
    let install = try XCTUnwrap(source.range(of: installToken))
    let superAwake = try XCTUnwrap(source.range(of: "super.awakeFromNib()"))
    let run = try XCTUnwrap(
      source.range(of: "flutterEngine.run(withEntrypoint: nil)")
    )
    XCTAssertLessThan(
      install.lowerBound,
      superAwake.lowerBound,
      "the channel belongs in awakeFromNib"
    )
    XCTAssertLessThan(
      install.lowerBound,
      run.lowerBound,
      "Dart may call the channel right after main; a late handler is a miss"
    )
  }

  func testUnknownMethodsStayNotImplemented() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    if case .notImplemented = messenger.invoke("downloadModel") {
      // Expected.
    } else {
      XCTFail("an unknown method must report not implemented")
    }
    XCTAssertTrue(backend.diskRequests.isEmpty)
    XCTAssertTrue(backend.beginRequests.isEmpty)
  }

  // MARK: - Disk capacity

  func testAvailableDiskBytesReadsVolumeCapacityWithoutCreatingPath() throws {
    let rootBytes = try ModelTransferChannel.availableDiskBytes(forPath: "/")
    XCTAssertGreaterThan(rootBytes, 0)

    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "d3200-model-transfer-\(UUID().uuidString)",
        isDirectory: true
      )
      .appendingPathComponent("models", isDirectory: true)
      .path
    XCTAssertFalse(FileManager.default.fileExists(atPath: missing))
    let futureBytes = try ModelTransferChannel.availableDiskBytes(
      forPath: missing
    )
    XCTAssertGreaterThan(futureBytes, 0)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: missing),
      "reading capacity must not create the probed directory"
    )
  }

  func testAvailableDiskBytesRejectsInvalidPaths() {
    let invalidPaths = [
      "",
      "relative/models",
      "~/models",
      "/tmp/bad\u{0}path",
      "/tmp/bad\npath",
      "/tmp/bad\u{7F}path",
      "/etc/hosts/child",
    ]
    for path in invalidPaths {
      XCTAssertThrowsError(
        try ModelTransferChannel.availableDiskBytes(forPath: path),
        "path \(path.debugDescription) must be rejected"
      ) { error in
        XCTAssertEqual(
          error as? ModelTransferDiskError,
          ModelTransferDiskError.invalidPath,
          "path \(path.debugDescription) threw \(error)"
        )
      }
    }
  }

  func testAvailableDiskBytesForwardsThePathAndKeepsLargeCounts() {
    let backend = FakeBackend()
    backend.diskResult = .success(5_000_000_000)
    let messenger = makeChannel(backend)

    guard case .success(let value) = messenger.invoke(
      "availableDiskBytes",
      arguments: ["path": "/tmp/model-transfer-check"]
    ) else {
      return XCTFail("availableDiskBytes must reply")
    }
    XCTAssertEqual(value as? Int, 5_000_000_000)
    XCTAssertEqual(backend.diskRequests, ["/tmp/model-transfer-check"])
  }

  func testAvailableDiskBytesRejectsMalformedArguments() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    let malformed: [Any?] = [
      nil,
      "not a dictionary",
      [:],
      ["path": 42],
      ["path": ""],
      ["path": "relative/models"],
      // The Flutter codec cuts a string at an embedded NUL before the handler
      // runs, so a NUL cannot arrive here; the newline still arrives intact.
      ["path": "/tmp/bad\npath"],
    ]
    for arguments in malformed {
      assertFlutterError(
        messenger.invoke("availableDiskBytes", arguments: arguments),
        code: "bad_args"
      )
    }
    XCTAssertTrue(
      backend.diskRequests.isEmpty,
      "malformed arguments must be rejected before touching the file system"
    )
  }

  func testAvailableDiskBytesMapsFailuresToFlutterErrorAndRecovers() {
    let backend = FakeBackend()
    backend.diskResult = .failure(
      NSError(
        domain: "ModelTransferChannelTests",
        code: 7,
        userInfo: [NSLocalizedDescriptionKey: "capacity probe failed"]
      )
    )
    let messenger = makeChannel(backend)

    assertFlutterError(
      messenger.invoke(
        "availableDiskBytes",
        arguments: ["path": "/tmp/model-transfer-check"]
      ),
      code: "disk_space_failed",
      messageContains: "capacity probe failed"
    )

    backend.diskResult = .failure(ModelTransferDiskError.invalidPath)
    assertFlutterError(
      messenger.invoke(
        "availableDiskBytes",
        arguments: ["path": "/tmp/model-transfer-check"]
      ),
      code: "bad_args"
    )

    backend.diskResult = .success(4096)
    guard case .success(let recovered) = messenger.invoke(
      "availableDiskBytes",
      arguments: ["path": "/tmp/model-transfer-check"]
    ) else {
      return XCTFail("the handler must keep answering after a failure")
    }
    XCTAssertEqual(recovered as? Int, 4096)
  }

  // MARK: - Proxy parsing

  func testProxyParserReturnsEmptyForMissingDisabledAndFlagsPACOnlySettings() {
    XCTAssertTrue(ModelTransferChannel.parseSystemProxySettings(nil).isEmpty)
    XCTAssertTrue(ModelTransferChannel.parseSystemProxySettings([:]).isEmpty)

    let disabled: [String: Any] = [
      "HTTPEnable": 0,
      "HTTPProxy": "http.proxy.invalid",
      "HTTPPort": 3128,
      "HTTPSEnable": false,
      "HTTPSProxy": "https.proxy.invalid",
      "HTTPSPort": 8443,
      "SOCKSEnable": 0,
      "SOCKSProxy": "socks.proxy.invalid",
      "SOCKSPort": 1080,
    ]
    XCTAssertTrue(
      ModelTransferChannel.parseSystemProxySettings(disabled).isEmpty
    )

    let pacOnly: [String: Any] = [
      "ProxyAutoConfigEnable": 1,
      "ProxyAutoConfigURLString": "http://pac.proxy.invalid/proxy.pac",
    ]
    let pacPayload = ModelTransferChannel.parseSystemProxySettings(pacOnly)
    XCTAssertEqual(pacPayload.count, 1)
    XCTAssertEqual(
      pacPayload[ModelTransferChannel.proxyAutoConfigKey] as? Bool,
      true,
      "PAC-only settings are flagged without resolving the script"
    )

    let pacDisabled: [String: Any] = [
      "ProxyAutoConfigEnable": 0,
      "ProxyAutoConfigURLString": "http://pac.proxy.invalid/proxy.pac",
    ]
    XCTAssertTrue(ModelTransferChannel.parseSystemProxySettings(pacDisabled).isEmpty)
  }

  func testProxyParserReadsHTTPProxy() {
    let payload = ModelTransferChannel.parseSystemProxySettings([
      "HTTPEnable": 1,
      "HTTPProxy": "http.proxy.invalid",
      "HTTPPort": 3128,
    ])
    XCTAssertEqual(Set(payload.keys), ["httpProxy", "httpPort"])
    XCTAssertEqual(payload["httpProxy"] as? String, "http.proxy.invalid")
    XCTAssertEqual(payload["httpPort"] as? Int, 3128)
  }

  func testProxyParserReadsHTTPSProxy() {
    let payload = ModelTransferChannel.parseSystemProxySettings([
      "HTTPSEnable": 1,
      "HTTPSProxy": "https.proxy.invalid",
      "HTTPSPort": 8443,
    ])
    XCTAssertEqual(Set(payload.keys), ["httpsProxy", "httpsPort"])
    XCTAssertEqual(payload["httpsProxy"] as? String, "https.proxy.invalid")
    XCTAssertEqual(payload["httpsPort"] as? Int, 8443)
  }

  func testProxyParserReadsSOCKSProxy() {
    let payload = ModelTransferChannel.parseSystemProxySettings([
      "SOCKSEnable": 1,
      "SOCKSProxy": "socks.proxy.invalid",
      "SOCKSPort": 1080,
    ])
    XCTAssertEqual(Set(payload.keys), ["socksProxy", "socksPort"])
    XCTAssertEqual(payload["socksProxy"] as? String, "socks.proxy.invalid")
    XCTAssertEqual(payload["socksPort"] as? Int, 1080)
  }

  func testProxyParserReadsAllProxiesFromCFNetworkStyleDictionary() {
    let raw: [String: Any] = [
      "HTTPEnable": NSNumber(value: 1),
      "HTTPProxy": "http.proxy.invalid",
      "HTTPPort": NSNumber(value: 3128),
      "HTTPSEnable": NSNumber(value: true),
      "HTTPSProxy": "https.proxy.invalid",
      "HTTPSPort": NSNumber(value: 8443),
      "SOCKSEnable": NSNumber(value: 1),
      "SOCKSProxy": "socks.proxy.invalid",
      "SOCKSPort": NSNumber(value: 1080),
      "ProxyAutoConfigEnable": NSNumber(value: 1),
      "ProxyAutoConfigURLString": "http://pac.proxy.invalid/proxy.pac",
      "ExceptionsList": ["localhost"],
    ]
    let payload = ModelTransferChannel.parseSystemProxySettings(raw)
    XCTAssertEqual(payload.count, 6)
    XCTAssertEqual(payload["httpProxy"] as? String, "http.proxy.invalid")
    XCTAssertEqual(payload["httpPort"] as? Int, 3128)
    XCTAssertEqual(payload["httpsProxy"] as? String, "https.proxy.invalid")
    XCTAssertEqual(payload["httpsPort"] as? Int, 8443)
    XCTAssertEqual(payload["socksProxy"] as? String, "socks.proxy.invalid")
    XCTAssertEqual(payload["socksPort"] as? Int, 1080)
  }

  func testProxyParserIgnoresPACWhenManualProxyIsPresent() {
    let raw: [String: Any] = [
      "ProxyAutoConfigEnable": 1,
      "ProxyAutoConfigURLString": "http://pac.proxy.invalid/proxy.pac",
      "HTTPEnable": 1,
      "HTTPProxy": "http.proxy.invalid",
      "HTTPPort": 8080,
    ]
    let payload = ModelTransferChannel.parseSystemProxySettings(raw)
    XCTAssertEqual(Set(payload.keys), ["httpProxy", "httpPort"])
  }

  func testProxyParserRejectsIllegalPorts() {
    let illegalPorts: [Any] = [
      0,
      -1,
      65_536,
      8080.5,
      "8080",
      NSNumber(value: 0),
      NSNumber(value: -80),
      NSNumber(value: 70_000),
      true,
      NSNull(),
    ]
    for port in illegalPorts {
      let payload = ModelTransferChannel.parseSystemProxySettings([
        "HTTPEnable": 1,
        "HTTPProxy": "http.proxy.invalid",
        "HTTPPort": port,
      ])
      XCTAssertTrue(
        payload.isEmpty,
        "port \(port) must be rejected instead of emitted"
      )
    }

    let missingPort = ModelTransferChannel.parseSystemProxySettings([
      "HTTPEnable": 1,
      "HTTPProxy": "http.proxy.invalid",
    ])
    XCTAssertTrue(missingPort.isEmpty)

    for port in [1, 65_535] {
      let payload = ModelTransferChannel.parseSystemProxySettings([
        "HTTPEnable": 1,
        "HTTPProxy": "http.proxy.invalid",
        "HTTPPort": port,
      ])
      XCTAssertEqual(payload["httpPort"] as? Int, port)
    }
  }

  func testProxyParserRequiresEnabledFlagAndUsableHost() {
    for host in ["", "   ", "proxy host.invalid", "\n"] {
      let payload = ModelTransferChannel.parseSystemProxySettings([
        "HTTPEnable": 1,
        "HTTPProxy": host,
        "HTTPPort": 8080,
      ])
      XCTAssertTrue(
        payload.isEmpty,
        "host \(host.debugDescription) must be rejected"
      )
    }

    let malformed: [[String: Any]] = [
      ["HTTPProxy": "http.proxy.invalid", "HTTPPort": 8080],
      ["HTTPEnable": 1, "HTTPPort": 8080],
      ["HTTPEnable": "1", "HTTPProxy": "http.proxy.invalid", "HTTPPort": 8080],
      ["HTTPEnable": 1, "HTTPProxy": 42, "HTTPPort": 8080],
    ]
    for raw in malformed {
      XCTAssertTrue(ModelTransferChannel.parseSystemProxySettings(raw).isEmpty)
    }

    let trimmed = ModelTransferChannel.parseSystemProxySettings([
      "HTTPEnable": 1,
      "HTTPProxy": "  http.proxy.invalid  ",
      "HTTPPort": 8080,
    ])
    XCTAssertEqual(trimmed["httpProxy"] as? String, "http.proxy.invalid")
    XCTAssertEqual(trimmed["httpPort"] as? Int, 8080)
  }

  func testSystemProxySettingsChannelParsesInjectedRawDictionary() {
    let backend = FakeBackend()
    backend.rawProxy = [
      "HTTPSEnable": 1,
      "HTTPSProxy": "https.proxy.invalid",
      "HTTPSPort": 8443,
    ]
    let messenger = makeChannel(backend)

    guard case .success(let value) = messenger.invoke("systemProxySettings")
    else {
      return XCTFail("systemProxySettings must reply")
    }
    let payload = value as? [String: Any]
    XCTAssertEqual(payload?["httpsProxy"] as? String, "https.proxy.invalid")
    XCTAssertEqual(payload?["httpsPort"] as? Int, 8443)
    XCTAssertNil(payload?["httpProxy"])

    backend.rawProxy = nil
    guard case .success(let empty) = messenger.invoke("systemProxySettings")
    else {
      return XCTFail("systemProxySettings must reply without a dictionary")
    }
    let emptyPayload = empty as? [String: Any]
    XCTAssertEqual(emptyPayload?.isEmpty, true)

    backend.rawProxy = [
      "ProxyAutoConfigEnable": 1,
      "ProxyAutoConfigURLString": "http://pac.proxy.invalid/proxy.pac",
    ]
    guard case .success(let pac) = messenger.invoke("systemProxySettings")
    else {
      return XCTFail("systemProxySettings must reply for PAC-only settings")
    }
    let pacPayload = pac as? [String: Any]
    XCTAssertEqual(pacPayload?.count, 1)
    XCTAssertEqual(pacPayload?[ModelTransferChannel.proxyAutoConfigKey] as? Bool, true)
  }

  func testLiveSystemProxySettingsParseToTheDocumentedShape() {
    let payload = ModelTransferChannel.parseSystemProxySettings(
      ModelTransferChannel.liveRawProxySettings()
    )
    let allowed: Set<String> = [
      "httpProxy",
      "httpPort",
      "httpsProxy",
      "httpsPort",
      "socksProxy",
      "socksPort",
      ModelTransferChannel.proxyAutoConfigKey,
    ]
    XCTAssertTrue(
      Set(payload.keys).isSubset(of: allowed),
      "unexpected proxy keys: \(payload.keys.sorted())"
    )
    for (key, value) in payload {
      if key == ModelTransferChannel.proxyAutoConfigKey {
        XCTAssertEqual(
          value as? Bool,
          true,
          "\(key) must be true when present"
        )
      } else if key.hasSuffix("Proxy") {
        let host = value as? String
        XCTAssertFalse(host?.isEmpty ?? true, "\(key) must be a non-empty host")
      } else {
        let port = value as? Int
        XCTAssertTrue(
          (1...65_535).contains(port ?? 0),
          "\(key) must be a valid port, got \(String(describing: value))"
        )
      }
    }
  }

  // MARK: - Activity tokens

  func testBeginActivityRequestsUserInitiatedAndIdleSystemSleepDisabled() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)

    guard case .success(let value) = messenger.invoke(
      "beginActivity",
      arguments: ["reason": "Local transcription"]
    ) else {
      return XCTFail("beginActivity must reply")
    }
    XCTAssertEqual(value as? Int, 1)
    XCTAssertEqual(backend.beginRequests.count, 1)
    let request = backend.beginRequests[0]
    XCTAssertEqual(request.reason, "Local transcription")
    XCTAssertTrue(request.options.contains(.userInitiated))
    XCTAssertTrue(request.options.contains(.idleSystemSleepDisabled))
    XCTAssertNotEqual(
      request.options.intersection(.idleSystemSleepDisabled).rawValue,
      0,
      "the engine activity must also disable idle system sleep"
    )
    XCTAssertTrue(
      ModelTransferChannel.activityOptions.contains(.idleSystemSleepDisabled)
    )
    XCTAssertTrue(backend.endedTokens.isEmpty)
  }

  func testEndActivityEndsTokenOnceAndIgnoresUnknownIDs() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    guard case .success(let rawID) = messenger.invoke(
      "beginActivity",
      arguments: ["reason": "Local transcription"]
    ), let id = rawID as? Int else {
      return XCTFail("beginActivity must return an integer id")
    }

    assertSuccessNil(
      messenger.invoke("endActivity", arguments: ["id": id])
    )
    XCTAssertEqual(backend.endedTokens.count, 1)
    XCTAssertTrue(backend.endedTokens[0] === backend.issuedTokens[0])

    assertSuccessNil(
      messenger.invoke("endActivity", arguments: ["id": id])
    )
    XCTAssertEqual(
      backend.endedTokens.count,
      1,
      "ending the same token twice must not call ProcessInfo again"
    )

    assertSuccessNil(
      messenger.invoke("endActivity", arguments: ["id": 99_999])
    )
    XCTAssertEqual(
      backend.endedTokens.count,
      1,
      "unknown ids are ignored"
    )
  }

  func testActivityTokensAreIndependent() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    guard case .success(let firstRaw) = messenger.invoke(
      "beginActivity",
      arguments: ["reason": "Local transcription"]
    ), let first = firstRaw as? Int else {
      return XCTFail("first beginActivity must succeed")
    }
    guard case .success(let secondRaw) = messenger.invoke(
      "beginActivity",
      arguments: ["reason": "Local transcription"]
    ), let second = secondRaw as? Int else {
      return XCTFail("second beginActivity must succeed")
    }
    XCTAssertNotEqual(first, second)
    XCTAssertEqual(backend.issuedTokens.count, 2)

    assertSuccessNil(
      messenger.invoke("endActivity", arguments: ["id": second])
    )
    XCTAssertEqual(backend.endedTokens.count, 1)
    XCTAssertTrue(backend.endedTokens[0] === backend.issuedTokens[1])

    assertSuccessNil(
      messenger.invoke("endActivity", arguments: ["id": first])
    )
    XCTAssertEqual(backend.endedTokens.count, 2)
    XCTAssertTrue(backend.endedTokens[1] === backend.issuedTokens[0])
  }

  func testBeginActivityRejectsMalformedReason() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    let malformed: [Any?] = [
      nil,
      "not a dictionary",
      [:],
      ["reason": 42],
      ["reason": ""],
      ["reason": "   \n"],
    ]
    for arguments in malformed {
      assertFlutterError(
        messenger.invoke("beginActivity", arguments: arguments),
        code: "bad_args"
      )
    }
    XCTAssertTrue(
      backend.beginRequests.isEmpty,
      "a malformed reason must not start an activity"
    )
  }

  func testEndActivityRejectsMalformedID() {
    let backend = FakeBackend()
    let messenger = makeChannel(backend)
    let malformed: [Any?] = [
      nil,
      "not a dictionary",
      [:],
      ["id": "1"],
      ["id": true],
      ["id": 1.5],
      ["id": NSNull()],
    ]
    for arguments in malformed {
      assertFlutterError(
        messenger.invoke("endActivity", arguments: arguments),
        code: "bad_args"
      )
    }
    for id in [-1, 0, 123_456] {
      assertSuccessNil(
        messenger.invoke("endActivity", arguments: ["id": id])
      )
    }
    XCTAssertTrue(
      backend.endedTokens.isEmpty,
      "malformed or unknown ids must not end any activity"
    )
  }

  func testReleasingTheChannelEndsOutstandingActivities() {
    let backend = FakeBackend()
    let messenger = RecordingMessenger()
    var channel: ModelTransferChannel? = ModelTransferChannel(
      operations: backend.operations()
    )
    channel?.install(messenger: messenger)
    guard case .success(let value) = messenger.invoke(
      "beginActivity",
      arguments: ["reason": "Local transcription"]
    ), value as? Int != nil else {
      return XCTFail("beginActivity must succeed before release")
    }
    XCTAssertTrue(backend.endedTokens.isEmpty)

    channel = nil
    XCTAssertEqual(backend.endedTokens.count, 1)
    XCTAssertTrue(backend.endedTokens[0] === backend.issuedTokens[0])
  }
}
