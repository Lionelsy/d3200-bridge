import CoreAudio
import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

/// Default-input native truth tables: the bundle-ID-only device selector, the
/// fail-closed `needsAttention` predicate, the inert-before-start listener
/// lifecycle and the asynchronous HAL dispatch.
///
/// The real HAL (plugin list, default-input read/write, property listeners)
/// needs a real sandboxed app and stays a device-only check. These tests
/// inject a synthetic status reader instead of reading the system default
/// input, and they never touch `AudioInputMonitor.shared`: the app-hosted
/// RunnerTests host already monitors through `MenuBarController.shared`.
final class AudioInputMonitorTests: XCTestCase {
  // MARK: - selectInputDevice

  func testSelectInputDeviceReturnsNilForAnEmptyPluginDeviceList() {
    XCTAssertNil(
      AudioInputMonitor.selectInputDevice(from: [], hasInput: { _ in true })
    )
  }

  func testSelectInputDeviceSkipsDevicesWithoutInputStreams() {
    XCTAssertEqual(
      AudioInputMonitor.selectInputDevice(
        from: [1, 2],
        hasInput: { $0 == 2 }
      ),
      2,
      "the device without input streams must be skipped"
    )
  }

  func testSelectInputDeviceKeepsTheFirstUsableDevice() {
    XCTAssertEqual(
      AudioInputMonitor.selectInputDevice(
        from: [3, 4],
        hasInput: { _ in true }
      ),
      3,
      "declaration order decides when several devices have input streams"
    )
  }

  // MARK: - needsAttention

  private func status(
    supported: Bool = true,
    pluginInstalled: Bool = true,
    deviceID: AudioDeviceID? = 42,
    isDefault: Bool? = false
  ) -> AudioInputStatus {
    AudioInputStatus(
      supported: supported,
      pluginInstalled: pluginInstalled,
      deviceID: deviceID,
      isDefault: isDefault,
      defaultInputName: nil
    )
  }

  func testNeedsAttentionIsFailClosed() {
    XCTAssertFalse(status(supported: false).needsAttention)
    XCTAssertFalse(
      status(pluginInstalled: false).needsAttention,
      "a missing plugin has no virtual microphone to switch to"
    )
    XCTAssertFalse(
      status(deviceID: nil).needsAttention,
      "no usable device must never warn about the default input"
    )
    XCTAssertFalse(
      status(isDefault: nil).needsAttention,
      "an unreadable default input is unknown, not a mismatch"
    )
    XCTAssertFalse(status(isDefault: true).needsAttention)
    XCTAssertTrue(status(isDefault: false).needsAttention)
  }

  // MARK: - Monitoring lifecycle

  func testAFreshMonitorIsInertAndStopIsIdempotent() {
    let monitor = AudioInputMonitor()
    XCTAssertFalse(monitor.isMonitoring)
    monitor.stopMonitoring()
    XCTAssertFalse(monitor.isMonitoring)
  }

  func testProbeConstantsMatchTheDriverIdentity() {
    XCTAssertEqual(
      AudioInputMonitor.pluginBundleID,
      "io.github.lionelsy.d3200mic.driver"
    )
    XCTAssertEqual(
      AudioInputMonitor.debounceInterval,
      0.5,
      accuracy: 0.0001,
      "the HAL notification burst must be coalesced over a 400-600 ms window"
    )
  }

  // MARK: - Asynchronous HAL dispatch

  /// The probe is constructed at launch (including the app-hosted test
  /// runner's host), so `init` must stay side-effect free: a HAL read there
  /// would block before the first window or test exists.
  ///
  /// `statusReader` is the injectable read the tests use instead of the real
  /// sound system; production leaves it nil and the monitor reads CoreAudio.
  func testConstructingTheProbeNeverReadsTheHal() {
    var reads = 0
    let monitor = AudioInputMonitor(statusReader: {
      reads += 1
      return AudioInputStatus.unsupported
    })

    XCTAssertEqual(reads, 0)
    XCTAssertEqual(monitor.status, .unsupported)
    XCTAssertFalse(monitor.isMonitoring)
  }

  /// The HAL read runs on a background queue; the completion (and with it the
  /// status update) is delivered on the main queue, so a stalled coreaudiod
  /// cannot freeze the UI.
  func testRefreshAsyncReadsOffMainAndCompletesOnMain() {
    let injected = syntheticStatus()
    let probe = HALReadProbe(status: injected)
    let monitor = AudioInputMonitor(statusReader: probe.read)
    let completed = expectation(description: "refresh completion")

    DispatchQueue.global(qos: .userInitiated).async {
      monitor.refreshAsync { status in
        XCTAssertTrue(
          Thread.isMainThread,
          "the completion must hop back to the main queue"
        )
        XCTAssertEqual(status, injected)
        completed.fulfill()
      }
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(probe.readCount, 1)
    XCTAssertFalse(
      probe.sawMainThreadRead,
      "the HAL read must not run on the main thread"
    )
    XCTAssertEqual(
      monitor.status,
      injected,
      "the synchronous snapshot must reflect the finished read"
    )
  }

  /// The asynchronous entry point must only schedule the read: a caller on the
  /// main thread returns immediately even when the HAL read is slow.
  func testRefreshAsyncDoesNotBlockTheCaller() {
    let probe = HALReadProbe(status: syntheticStatus(), delay: 0.15)
    let monitor = AudioInputMonitor(statusReader: probe.read)
    let completed = expectation(description: "refresh completion")
    var completedInline = true

    let start = ProcessInfo.processInfo.systemUptime
    monitor.refreshAsync { _ in
      completedInline = false
      completed.fulfill()
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start

    XCTAssertLessThan(
      elapsed,
      0.12,
      "refreshAsync must only schedule the HAL read"
    )
    XCTAssertTrue(
      completedInline,
      "the completion must not run before the call returns"
    )
    wait(for: [completed], timeout: 5)
    XCTAssertFalse(completedInline)
  }

  /// Concurrent callers share one serial HAL queue: reads never overlap, every
  /// call completes exactly once and no read lands on the main thread.
  func testConcurrentProbeCallsStaySerializedAndAllComplete() {
    // No usable device: the switch attempt returns false before it could write
    // the system default input, so this stays a read-only exercise.
    let probe = HALReadProbe(
      status: syntheticStatus(deviceID: nil, isDefault: nil),
      delay: 0.02
    )
    let monitor = AudioInputMonitor(statusReader: probe.read)
    let completions = expectation(description: "every call completed")
    completions.expectedFulfillmentCount = 12
    let fanOut = DispatchQueue(
      label: "soundcore.tests.audioInput.fanout",
      attributes: .concurrent
    )

    for index in 0..<12 {
      fanOut.async {
        if index.isMultiple(of: 2) {
          monitor.refreshAsync { _ in completions.fulfill() }
        } else {
          monitor.setAsDefaultAsync { _ in completions.fulfill() }
        }
      }
    }

    wait(for: [completions], timeout: 10)
    XCTAssertEqual(
      probe.peakConcurrency,
      1,
      "HAL reads must run on one serial queue"
    )
    XCTAssertFalse(probe.sawMainThreadRead)
    XCTAssertGreaterThanOrEqual(probe.readCount, 1)
    XCTAssertLessThanOrEqual(probe.readCount, 12)
  }

  /// A missing virtual microphone must fail the switch without writing the
  /// system default input, and the answer still arrives on the main queue.
  func testSetAsDefaultAsyncReportsUnknownDeviceWithoutWriting() {
    let probe = HALReadProbe(
      status: syntheticStatus(deviceID: nil, isDefault: nil)
    )
    let monitor = AudioInputMonitor(statusReader: probe.read)
    let completed = expectation(description: "switch completion")

    DispatchQueue.global(qos: .userInitiated).async {
      monitor.setAsDefaultAsync { switched in
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertFalse(switched)
        completed.fulfill()
      }
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(
      probe.readCount,
      1,
      "the attempt must read the current status once"
    )
  }

  /// An already-default device succeeds without a second HAL write. The ID is
  /// synthetic: even a regression that reached the write path could not touch
  /// a real device.
  func testSetAsDefaultAsyncAcceptsAnAlreadyDefaultDevice() {
    let probe = HALReadProbe(
      status: syntheticStatus(
        deviceID: AudioDeviceID(UInt32.max),
        isDefault: true
      )
    )
    let monitor = AudioInputMonitor(statusReader: probe.read)
    let completed = expectation(description: "switch completion")

    DispatchQueue.global(qos: .userInitiated).async {
      monitor.setAsDefaultAsync { switched in
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertTrue(switched)
        completed.fulfill()
      }
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(
      probe.readCount,
      1,
      "an already-default device must not be written again"
    )
  }

  // MARK: - Default-input write verification

  /// The HAL write's own return status is not proof that the sandbox applied
  /// it. After `noErr` the probe must re-read the system default input and
  /// report success only when the device really became the default.
  func testSwitchConfirmsTheWriteByReReadingTheDefaultInput() {
    var current = syntheticStatus(isDefault: false)
    var writes: [AudioDeviceID] = []
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { device in
        writes.append(device)
        current.isDefault = true
        return true
      }
    )

    XCTAssertTrue(monitor.setAsDefault())
    XCTAssertEqual(writes, [42], "the write must target the probed device once")
    XCTAssertEqual(monitor.status.isDefault, true)
    XCTAssertFalse(monitor.status.needsAttention)
  }

  /// A sandboxed write can return success while the system keeps the previous
  /// default. That is a failed switch: the caller has to fall back to opening
  /// the sound settings, and the cached status must keep warning.
  func testSwitchReportsFailureWhenTheWriteIsSilentlyIgnored() {
    let current = syntheticStatus(isDefault: false)
    var writes = 0
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { _ in
        writes += 1
        return true // "noErr", but the system default did not change
      }
    )

    XCTAssertFalse(monitor.setAsDefault())
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(monitor.status.isDefault, false)
    XCTAssertTrue(
      monitor.status.needsAttention,
      "the warning must stay while the device is still not the default"
    )
  }

  /// An unreadable post-write state is unknown, not success. The switch must
  /// fail closed and leave `needsAttention` gated on a known mismatch.
  func testSwitchRequiresAPositiveConfirmationAfterTheWrite() {
    var current = syntheticStatus(isDefault: false)
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { _ in
        current.isDefault = nil
        return true
      }
    )

    XCTAssertFalse(monitor.setAsDefault())
    XCTAssertNil(monitor.status.isDefault)
    XCTAssertFalse(
      monitor.status.needsAttention,
      "an unknown default input must not raise the mismatch warning"
    )
  }

  /// The already-default short-circuit must not call the writer at all.
  func testSwitchDoesNotWriteAnAlreadyDefaultDevice() {
    let current = syntheticStatus(isDefault: true)
    var writes = 0
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { _ in
        writes += 1
        return true
      }
    )

    XCTAssertTrue(monitor.setAsDefault())
    XCTAssertEqual(writes, 0)
  }

  /// The asynchronous entry point must deliver the same verified result on
  /// the main queue, not just the raw write status.
  func testSetAsDefaultAsyncReportsASilentlyIgnoredWrite() {
    let current = syntheticStatus(isDefault: false)
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { _ in true }
    )
    let completed = expectation(description: "switch completion")

    DispatchQueue.global(qos: .userInitiated).async {
      monitor.setAsDefaultAsync { switched in
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertFalse(switched)
        completed.fulfill()
      }
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(monitor.status.isDefault, false)
  }

  // MARK: - Monitoring start dispatch

  /// The plug-in lookup is a HAL read. It must run on the monitor's background
  /// queue, never on the main thread, and only the completed snapshot may be
  /// published back to the main thread.
  func testStartMonitoringLooksUpThePluginOffTheMainThread() {
    let lookedUp = expectation(description: "plugin lookup")
    let lock = NSLock()
    var lookedUpOnMain = true
    var bundleIDs: [String] = []
    let monitor = AudioInputMonitor(
      pluginObjectLookup: { bundleID in
        lock.lock()
        lookedUpOnMain = Thread.isMainThread
        bundleIDs.append(bundleID)
        lock.unlock()
        lookedUp.fulfill()
        return nil // no plug-in: no listener to add, the lookup still counts
      }
    )

    monitor.startMonitoring { _ in }
    wait(for: [lookedUp], timeout: 5)

    lock.lock()
    let onMain = lookedUpOnMain
    let ids = bundleIDs
    lock.unlock()
    XCTAssertFalse(onMain, "the HAL plug-in lookup must not run on main")
    XCTAssertEqual(ids, [AudioInputMonitor.pluginBundleID])
    XCTAssertTrue(
      spinRunLoop { monitor.isMonitoring },
      "the monitor must report started once the background setup finishes"
    )
    monitor.stopMonitoring()
    XCTAssertFalse(monitor.isMonitoring)
  }

  /// A stop that lands while the background start is still in flight must
  /// win. The late completion may publish its snapshot but must not flip the
  /// monitor back to started.
  func testStoppingDuringThePluginLookupLeavesTheMonitorStopped() {
    let started = expectation(description: "plugin lookup started")
    let returning = expectation(description: "plugin lookup returning")
    let release = DispatchSemaphore(value: 0)
    let monitor = AudioInputMonitor(
      pluginObjectLookup: { _ in
        started.fulfill()
        _ = release.wait(timeout: .now() + 0.5)
        returning.fulfill()
        return nil
      }
    )

    monitor.startMonitoring { _ in }
    wait(for: [started], timeout: 5)
    monitor.stopMonitoring()
    release.signal()
    wait(for: [returning], timeout: 5)
    // Give the completion hop to the main queue time to run; a wrong
    // implementation re-enables the monitor there.
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    XCTAssertFalse(
      monitor.isMonitoring,
      "stopMonitoring must survive a start that was still in flight"
    )
  }

  @discardableResult
  private func spinRunLoop(
    until condition: () -> Bool,
    timeout: TimeInterval = 2
  ) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
  }

  private func syntheticStatus(
    deviceID: AudioDeviceID? = 42,
    isDefault: Bool? = false
  ) -> AudioInputStatus {
    AudioInputStatus(
      supported: true,
      pluginInstalled: true,
      deviceID: deviceID,
      isDefault: isDefault,
      defaultInputName: "Virtual Mic"
    )
  }
}

/// Thread-safe recorder around an injected HAL read. `delay` keeps a read busy
/// long enough for the serialization test to observe overlapping calls.
private final class HALReadProbe {
  private let status: AudioInputStatus
  private let delay: TimeInterval
  private let lock = NSLock()
  private var activeReads = 0
  private var peakActiveReads = 0
  private var reads = 0
  private var mainThreadReads = 0

  init(status: AudioInputStatus, delay: TimeInterval = 0) {
    self.status = status
    self.delay = delay
  }

  func read() -> AudioInputStatus {
    lock.lock()
    reads += 1
    activeReads += 1
    peakActiveReads = max(peakActiveReads, activeReads)
    if Thread.isMainThread {
      mainThreadReads += 1
    }
    lock.unlock()

    if delay > 0 {
      Thread.sleep(forTimeInterval: delay)
    }

    lock.lock()
    activeReads -= 1
    lock.unlock()
    return status
  }

  var readCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return reads
  }

  var peakConcurrency: Int {
    lock.lock()
    defer { lock.unlock() }
    return peakActiveReads
  }

  var sawMainThreadRead: Bool {
    lock.lock()
    defer { lock.unlock() }
    return mainThreadReads > 0
  }
}

// MARK: - soundcore/audioInput channel

/// Async-capable probe fake for the channel tests. Environmental reads and
/// writes are recorded so the tests can prove the channel uses the
/// asynchronous entry points instead of blocking the main thread.
private final class AsyncAudioInputFake: AudioInputMonitoring {
  var status: AudioInputStatus
  var isMonitoring = false
  var refreshDelay: TimeInterval = 0.05
  var setDefaultResult = false
  private(set) var refreshCalls = 0
  private(set) var refreshAsyncCalls = 0
  private(set) var setDefaultCalls = 0
  private(set) var setDefaultAsyncCalls = 0

  init(status: AudioInputStatus) {
    self.status = status
  }

  func refresh() -> AudioInputStatus {
    refreshCalls += 1
    return status
  }

  func refreshAsync(completion: @escaping (AudioInputStatus) -> Void) {
    refreshAsyncCalls += 1
    let value = status
    DispatchQueue.main.asyncAfter(
      deadline: .now() + refreshDelay
    ) { [weak self] in
      guard let self else { return }
      self.status = value
      completion(value)
    }
  }

  func startMonitoring(onChange: @escaping (AudioInputStatus) -> Void) {
    isMonitoring = true
  }

  func stopMonitoring() {
    isMonitoring = false
  }

  func setAsDefault() -> Bool {
    setDefaultCalls += 1
    return setDefaultResult
  }

  func setAsDefaultAsync(completion: @escaping (Bool) -> Void) {
    setDefaultAsyncCalls += 1
    let result = setDefaultResult
    DispatchQueue.main.asyncAfter(deadline: .now() + refreshDelay) {
      completion(result)
    }
  }

  // MARK: Auto-restore and push surface

  /// Applied switch values, in call order.
  private(set) var autoRestoreValues: [Bool] = []
  private(set) var autoRestoreEnabled = false

  @discardableResult
  func setAutoRestoreEnabled(_ enabled: Bool) -> Bool {
    autoRestoreValues.append(enabled)
    autoRestoreEnabled = enabled
    return autoRestoreEnabled
  }

  private(set) var statusObservers: [UUID: (AudioInputStatus) -> Void] = [:]

  func addStatusObserver(
    _ observer: @escaping (AudioInputStatus) -> Void
  ) -> UUID {
    let token = UUID()
    statusObservers[token] = observer
    return token
  }

  func removeStatusObserver(_ id: UUID) {
    statusObservers.removeValue(forKey: id)
  }

  var autoRestorePausedHandler: (() -> Void)?

  /// Publishes one reading to every registered observer, like the monitor does
  /// after a HAL change.
  func publish(_ next: AudioInputStatus) {
    status = next
    for observer in statusObservers.values { observer(next) }
  }

  /// Fires the breaker callback, like the monitor does after a trip.
  func triggerPause() {
    autoRestorePausedHandler?()
  }
}

/// Minimal binary messenger that forwards an encoded method call to the
/// installed channel handler and records the reply whenever it arrives.
private final class ReplyRecordingMessenger: NSObject, FlutterBinaryMessenger {
  struct OutboundCall {
    let channel: String
    let method: String
    let arguments: Any?
  }

  private(set) var handler: FlutterBinaryMessageHandler?
  private(set) var outbound: [OutboundCall] = []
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
    // A push is fire-and-forget; answering with an empty success envelope
    // mirrors a live Dart isolate and keeps the channel quiet about a missing
    // plugin.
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

  /// Every recorded push on `method`, decoded like the Dart side would.
  func calls(_ method: String) -> [OutboundCall] {
    outbound.filter { $0.method == method }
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

  /// Returns whether the handler replied synchronously. An asynchronous reply
  /// arrives through `reply` on whatever queue the channel uses.
  @discardableResult
  func invoke(
    _ method: String,
    arguments: Any?,
    reply: @escaping (Any?) -> Void
  ) -> Bool {
    guard let handler else {
      reply(nil)
      return true
    }
    let message = codec.encode(
      FlutterMethodCall(methodName: method, arguments: arguments)
    )
    var repliedSynchronously = false
    handler(message) { [codec] data in
      repliedSynchronously = true
      guard let data, !data.isEmpty else {
        reply(nil)
        return
      }
      reply(codec.decodeEnvelope(data))
    }
    return repliedSynchronously
  }
}

/// The channel must never answer from a synchronous HAL read: both commands
/// wait for the asynchronous probe and reply on the main queue.
///
/// `AudioInputChannel(controller:)` is the injection seam (production keeps
/// `MenuBarController.shared` as the default) so these tests never replace the
/// host app's probe.
final class AudioInputChannelAsyncReplyTests: XCTestCase {
  private func syntheticStatus(isDefault: Bool? = false) -> AudioInputStatus {
    AudioInputStatus(
      supported: true,
      pluginInstalled: true,
      deviceID: 42,
      isDefault: isDefault,
      defaultInputName: "Virtual Mic"
    )
  }

  func testStatusRepliesOnMainAfterTheAsyncProbeCompletes() {
    let controller = MenuBarController()
    let fake = AsyncAudioInputFake(status: syntheticStatus())
    controller.audioInputMonitor = fake
    let channel = AudioInputChannel(controller: controller)
    let messenger = ReplyRecordingMessenger()
    channel.install(messenger: messenger)

    var reply: Any?
    var repliedOnMain = false
    let answered = expectation(description: "status reply")
    let repliedSynchronously = messenger.invoke(
      "status",
      arguments: nil
    ) { value in
      reply = value
      repliedOnMain = Thread.isMainThread
      answered.fulfill()
    }

    XCTAssertFalse(
      repliedSynchronously,
      "status must wait for the asynchronous probe"
    )
    XCTAssertGreaterThanOrEqual(
      fake.refreshAsyncCalls,
      1,
      "status must refresh through the asynchronous probe"
    )
    XCTAssertEqual(
      fake.refreshCalls,
      0,
      "the channel must not read the HAL on the main thread"
    )

    wait(for: [answered], timeout: 5)
    XCTAssertTrue(repliedOnMain)
    let payload = reply as? [String: Any]
    XCTAssertEqual((payload?["deviceID"] as? NSNumber)?.intValue, 42)
    XCTAssertEqual((payload?["supported"] as? NSNumber)?.boolValue, true)
    XCTAssertEqual((payload?["isDefault"] as? NSNumber)?.boolValue, false)
  }

  func testSetDefaultRepliesOnMainAfterTheAsyncAttempt() {
    let controller = MenuBarController()
    let fake = AsyncAudioInputFake(status: syntheticStatus())
    fake.setDefaultResult = true
    controller.audioInputMonitor = fake
    let channel = AudioInputChannel(controller: controller)
    let messenger = ReplyRecordingMessenger()
    channel.install(messenger: messenger)

    var reply: Any?
    var repliedOnMain = false
    let answered = expectation(description: "setDefault reply")
    let repliedSynchronously = messenger.invoke(
      "setDefault",
      arguments: nil
    ) { value in
      reply = value
      repliedOnMain = Thread.isMainThread
      answered.fulfill()
    }

    XCTAssertFalse(
      repliedSynchronously,
      "setDefault must wait for the asynchronous switch attempt"
    )
    XCTAssertGreaterThanOrEqual(
      fake.setDefaultAsyncCalls,
      1,
      "setDefault must switch through the asynchronous attempt"
    )
    XCTAssertEqual(
      fake.setDefaultCalls,
      0,
      "the channel must not write the HAL on the main thread"
    )

    wait(for: [answered], timeout: 5)
    XCTAssertTrue(repliedOnMain)
    XCTAssertEqual((reply as? NSNumber)?.boolValue, true)
  }

  /// Lets any main-queue hop the channel performs run before an assertion.
  private func drainMainQueue(_ interval: TimeInterval = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(interval))
  }

  /// Both pushes are observable through the messenger: they carry the status
  /// dictionary and go quiet after unsubscribe.
  func testPushesAreRecordedAndStopAfterUnsubscribe() {
    let controller = MenuBarController()
    let fake = AsyncAudioInputFake(status: syntheticStatus())
    controller.audioInputMonitor = fake
    let channel = AudioInputChannel(controller: controller)
    let messenger = ReplyRecordingMessenger()
    channel.install(messenger: messenger)

    var subscribed: Any?
    XCTAssertTrue(
      messenger.invoke("subscribe", arguments: nil) { subscribed = $0 }
    )
    XCTAssertEqual((subscribed as? NSNumber)?.boolValue, true)
    XCTAssertEqual(fake.statusObservers.count, 1)
    XCTAssertTrue(messenger.calls("statusChanged").isEmpty)

    let changed = syntheticStatus(isDefault: true)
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

    var unsubscribed: Any?
    XCTAssertTrue(
      messenger.invoke("unsubscribe", arguments: nil) { unsubscribed = $0 }
    )
    XCTAssertEqual((unsubscribed as? NSNumber)?.boolValue, true)
    XCTAssertTrue(fake.statusObservers.isEmpty)

    fake.publish(syntheticStatus())
    fake.triggerPause()
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls("statusChanged").count,
      1,
      "no status push may follow the unsubscribe"
    )
    XCTAssertTrue(messenger.calls("autoRestorePaused").isEmpty)
  }

  // MARK: - Sound settings deep link

  /// macOS 12 has no Sound-Settings extension pane, so the old URL opened
  /// nothing at all there. The mapping is one pure function over the running
  /// major version.
  func testSoundSettingsLinkUsesTheLegacyPaneBeforeMacOS13() {
    for major in [10, 11, 12] {
      XCTAssertEqual(
        AudioInputChannel.soundSettingsURL(macOSMajorVersion: major)?
          .absoluteString,
        "x-apple.systempreferences:com.apple.preference.sound?input",
        "macOS \(major) has no Sound-Settings extension pane"
      )
    }
  }

  func testSoundSettingsLinkUsesTheExtensionFromMacOS13() {
    for major in [13, 14, 15, 26] {
      XCTAssertEqual(
        AudioInputChannel.soundSettingsURL(macOSMajorVersion: major)?
          .absoluteString,
        "x-apple.systempreferences:com.apple.Sound-Settings.extension",
        "macOS \(major) ships the Sound-Settings extension pane"
      )
    }
  }

  func testSoundSettingsLinkSwitchesExactlyAtTheMajorVersionBoundary() {
    let legacy = AudioInputChannel.soundSettingsURL(macOSMajorVersion: 12)?
      .absoluteString
    let modern = AudioInputChannel.soundSettingsURL(macOSMajorVersion: 13)?
      .absoluteString

    XCTAssertNotNil(legacy)
    XCTAssertNotNil(modern)
    XCTAssertNotEqual(legacy, modern)
  }
}
