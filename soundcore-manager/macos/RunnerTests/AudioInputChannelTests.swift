import CoreAudio
import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

/// The `soundcore/audioInput` channel: the new switch/subscribe commands, the
/// two native→Dart pushes and the status payload shape.
///
/// The channel is installed on a recording messenger, so the tests observe the
/// exact bytes it pushes without a running Dart isolate. The probe is a fake;
/// nothing here reads or writes CoreAudio.
final class AudioInputChannelTests: XCTestCase {
  // MARK: - Fixtures

  private func attentionStatus(
    deviceID: AudioDeviceID? = 42,
    isDefault: Bool? = false,
    name: String? = "MacBook Pro Microphone"
  ) -> AudioInputStatus {
    // Field-by-field so the tests do not depend on the declaration order of
    // the status struct.
    var value = AudioInputStatus.unsupported
    value.supported = true
    value.pluginInstalled = true
    value.deviceID = deviceID
    value.isDefault = isDefault
    value.defaultInputName = name
    return value
  }

  /// Records every call the channel pushes and answers unpublished requests
  /// like a live Dart isolate. Also dispatches inbound calls to the installed
  /// handler.
  private final class RecordingMessenger: NSObject, FlutterBinaryMessenger {
    struct OutboundCall {
      let channel: String
      let method: String
      let arguments: Any?
    }

    enum Reply {
      case success(Any?)
      case notImplemented
      case noReply
    }

    private(set) var outbound: [OutboundCall] = []
    private var handler: FlutterBinaryMessageHandler?
    private let codec: FlutterMethodCodec =
      FlutterStandardMethodCodec.sharedInstance()

    func send(onChannel channel: String, message: Data?) {
      record(channel: channel, message: message)
    }

    func send(
      onChannel channel: String,
      message: Data?,
      binaryReply callback: FlutterBinaryReply?
    ) {
      record(channel: channel, message: message)
      // A push is fire-and-forget; a nil reply would surface as a missing
      // plugin, so answer with an empty success envelope like a real client.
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

    func calls(_ method: String) -> [OutboundCall] {
      outbound.filter { $0.method == method }
    }

    /// One inbound method call; waits for the reply so an asynchronous answer
    /// is observable too.
    func invoke(_ method: String, arguments: Any? = nil) -> Reply {
      guard let handler else { return .notImplemented }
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
          outcome = .success(error)
          return
        }
        outcome = .success(decoded)
      }
      let deadline = Date().addingTimeInterval(2)
      while case .noReply = outcome, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
      }
      return outcome
    }

    private func record(channel: String, message: Data?) {
      guard let message else { return }
      let call = codec.decodeMethodCall(message)
      outbound.append(
        OutboundCall(
          channel: channel,
          method: call.method,
          arguments: call.arguments
        )
      )
    }
  }

  /// Probe fake: records the switch requests and can drive both pushes.
  private final class RecordingAudioInputMonitor: AudioInputMonitoring {
    var status: AudioInputStatus
    var isMonitoring = false
    private(set) var setAutoRestoreRequests: [Bool] = []
    private(set) var addObserverCount = 0
    private(set) var removeObserverCount = 0
    var autoRestorePausedHandler: (() -> Void)?
    private var observers: [UUID: (AudioInputStatus) -> Void] = [:]

    init(status: AudioInputStatus) {
      self.status = status
    }

    func refresh() -> AudioInputStatus { status }

    func refreshAsync(completion: @escaping (AudioInputStatus) -> Void) {
      let value = status
      DispatchQueue.main.async { completion(value) }
    }

    func startMonitoring(onChange: @escaping (AudioInputStatus) -> Void) {
      isMonitoring = true
    }

    func stopMonitoring() {
      isMonitoring = false
    }

    func setAsDefault() -> Bool { false }

    func setAsDefaultAsync(completion: @escaping (Bool) -> Void) {
      DispatchQueue.main.async { completion(false) }
    }

    func setAutoRestoreEnabled(_ enabled: Bool) -> Bool {
      setAutoRestoreRequests.append(enabled)
      return enabled
    }

    func addStatusObserver(
      _ observer: @escaping (AudioInputStatus) -> Void
    ) -> UUID {
      addObserverCount += 1
      let token = UUID()
      observers[token] = observer
      return token
    }

    func removeStatusObserver(_ id: UUID) {
      removeObserverCount += 1
      observers.removeValue(forKey: id)
    }

    /// Publishes one reading like the monitor does after a HAL change.
    func publish(_ next: AudioInputStatus) {
      status = next
      for observer in observers.values { observer(next) }
    }

    func triggerPause() {
      autoRestorePausedHandler?()
    }
  }

  /// Keeps every installed channel alive until the test ends: the messenger
  /// only holds the handler, and the handler holds the channel weakly.
  private var installedChannels: [AudioInputChannel] = []

  /// Lets any main-queue hop the channel performs before an assertion runs.
  /// A push that is delayed for the main thread still satisfies the contract;
  /// a push that never arrives still fails.
  private func drainMainQueue(_ interval: TimeInterval = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(interval))
  }

  override func tearDown() {
    installedChannels.removeAll()
    super.tearDown()
  }

  private func makeChannel(
    monitor: RecordingAudioInputMonitor,
    messenger: RecordingMessenger
  ) {
    let controller = MenuBarController()
    controller.audioInputMonitor = monitor
    let channel = AudioInputChannel(controller: controller)
    channel.install(messenger: messenger)
    installedChannels.append(channel)
  }

  // MARK: - Push subscription

  func testTheStatusPushFollowsTheDartSubscription() {
    let fake = RecordingAudioInputMonitor(status: attentionStatus())
    let messenger = RecordingMessenger()
    makeChannel(monitor: fake, messenger: messenger)

    // Before any subscribe the channel must stay silent.
    fake.publish(attentionStatus(isDefault: true))
    drainMainQueue()
    XCTAssertTrue(messenger.outbound.isEmpty)
    XCTAssertEqual(fake.addObserverCount, 0)

    guard case let .success(subscribed) = messenger.invoke("subscribe") else {
      return XCTFail("subscribe must reply")
    }
    XCTAssertEqual(subscribed as? Bool, true)
    XCTAssertEqual(fake.addObserverCount, 1)

    XCTAssertTrue(messenger.calls("statusChanged").isEmpty)

    let changed = attentionStatus(isDefault: true, name: "MacBook Pro Microphone")
    fake.publish(changed)
    drainMainQueue()
    let pushes = messenger.calls("statusChanged")
    XCTAssertEqual(pushes.count, 1)
    XCTAssertEqual(pushes.first?.channel, AudioInputChannel.channelName)
    XCTAssertEqual(
      pushes.first?.arguments as? NSDictionary,
      changed.dictionary as NSDictionary,
      "the push carries exactly the status dictionary"
    )

    guard case let .success(again) = messenger.invoke("subscribe") else {
      return XCTFail("a repeated subscribe must reply")
    }
    XCTAssertEqual(again as? Bool, true)
    XCTAssertEqual(
      fake.addObserverCount,
      1,
      "a repeated subscribe must not register a second observer"
    )

    guard case let .success(unsubscribed) = messenger.invoke("unsubscribe") else {
      return XCTFail("unsubscribe must reply")
    }
    XCTAssertEqual(unsubscribed as? Bool, true)
    XCTAssertEqual(fake.removeObserverCount, 1)

    fake.publish(attentionStatus())
    fake.triggerPause()
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls("statusChanged").count,
      1,
      "no status push may follow the unsubscribe"
    )
    XCTAssertTrue(messenger.calls("autoRestorePaused").isEmpty)

    guard case let .success(secondUnsubscribe) = messenger.invoke("unsubscribe")
    else {
      return XCTFail("a repeated unsubscribe must reply")
    }
    XCTAssertEqual(secondUnsubscribe as? Bool, true)
    XCTAssertEqual(
      fake.removeObserverCount,
      1,
      "a repeated unsubscribe must not remove anything twice"
    )
  }

  func testThePausePushOnlyRunsWhileSubscribed() {
    let fake = RecordingAudioInputMonitor(status: attentionStatus())
    let messenger = RecordingMessenger()
    makeChannel(monitor: fake, messenger: messenger)

    fake.triggerPause()
    drainMainQueue()
    XCTAssertTrue(
      messenger.calls("autoRestorePaused").isEmpty,
      "an unsubscribed channel must not push"
    )

    _ = messenger.invoke("subscribe")
    fake.triggerPause()
    drainMainQueue()

    let pauses = messenger.calls("autoRestorePaused")
    XCTAssertEqual(pauses.count, 1)
    XCTAssertEqual(pauses.first?.channel, AudioInputChannel.channelName)
    XCTAssertNil(pauses.first?.arguments)
  }

  func testAPushPayloadWithoutADisplayNameKeepsFourKeys() {
    let fake = RecordingAudioInputMonitor(status: attentionStatus())
    let messenger = RecordingMessenger()
    makeChannel(monitor: fake, messenger: messenger)
    _ = messenger.invoke("subscribe")

    let unnamed = attentionStatus(name: nil)
    fake.publish(unnamed)
    drainMainQueue()

    let payload = messenger.calls("statusChanged").first?.arguments
      as? NSDictionary
    XCTAssertEqual(
      payload,
      unnamed.dictionary as NSDictionary,
      "a missing display name must omit the key instead of fabricating one"
    )
    XCTAssertNil(payload?["defaultInputName"])
    XCTAssertNil(
      payload?["defaultDeviceID"],
      "the internal device comparison must never reach Dart"
    )
  }

  // MARK: - Switch command

  func testSetAutoRestoreForwardsTheSwitchAndRepliesTheAppliedValue() {
    let fake = RecordingAudioInputMonitor(status: attentionStatus())
    let messenger = RecordingMessenger()
    makeChannel(monitor: fake, messenger: messenger)

    guard case let .success(enabled) = messenger.invoke(
      "setAutoRestore",
      arguments: true
    ) else {
      return XCTFail("setAutoRestore must reply")
    }
    XCTAssertEqual(enabled as? Bool, true)
    XCTAssertEqual(fake.setAutoRestoreRequests, [true])

    guard case let .success(disabled) = messenger.invoke(
      "setAutoRestore",
      arguments: false
    ) else {
      return XCTFail("setAutoRestore must reply")
    }
    XCTAssertEqual(disabled as? Bool, false)
    XCTAssertEqual(fake.setAutoRestoreRequests, [true, false])

    guard case let .success(bad) = messenger.invoke(
      "setAutoRestore",
      arguments: "yes"
    ) else {
      return XCTFail("a malformed switch must still reply")
    }
    XCTAssertEqual(bad as? Bool, false)
    XCTAssertEqual(
      fake.setAutoRestoreRequests,
      [true, false],
      "a malformed argument must not be turned into a switch value"
    )
  }

  func testUnknownMethodsStayNotImplemented() {
    let fake = RecordingAudioInputMonitor(status: attentionStatus())
    let messenger = RecordingMessenger()
    makeChannel(monitor: fake, messenger: messenger)

    if case .notImplemented = messenger.invoke("bogus") {
      // Expected.
    } else {
      XCTFail("an unknown method must report not implemented")
    }
  }

  // MARK: - Status payload shape

  func testTheDictionaryCarriesFiveKeysAndNeverTheInternalDeviceID() {
    var full = attentionStatus()
    full.defaultDeviceID = 42

    let payload = full.dictionary
    XCTAssertEqual(
      Set(payload.keys),
      Set([
        "supported",
        "pluginInstalled",
        "deviceID",
        "isDefault",
        "defaultInputName",
      ]),
      "the wire payload keeps its documented five keys"
    )
    XCTAssertEqual(payload.count, 5)
    XCTAssertNil(
      payload["defaultDeviceID"],
      "the default-input device ID is an internal comparison seam"
    )

    var unnamed = full
    unnamed.defaultInputName = nil
    XCTAssertEqual(unnamed.dictionary.count, 4)
    XCTAssertNil(unnamed.dictionary["defaultDeviceID"])
  }
}
