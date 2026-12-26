import Cocoa
import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

/// Reply of the fake binary messenger used by the window channel tests.
private enum ChannelReply {
  case value(Any?)
  case notImplemented
  case noReply
  case noHandler
}

/// One call the channel sent back to Dart, decoded from its envelope.
private struct RecordedOutboundCall {
  let channel: String
  let method: String
  let arguments: Any?
  let onMainThread: Bool
}

/// Minimal `FlutterBinaryMessenger` that records the handler installed by
/// `FlutterMethodChannel.setMethodCallHandler`, lets a test invoke it with
/// a standard-codec-encoded `FlutterMethodCall`, and captures calls the
/// channel sends in the other direction.
private final class TestBinaryMessenger: NSObject, FlutterBinaryMessenger {
  private let codec = FlutterStandardMethodCodec.sharedInstance()
  private(set) var handler: FlutterBinaryMessageHandler?
  private(set) var installedChannels: [String] = []
  private(set) var outbound: [RecordedOutboundCall] = []

  func send(onChannel channel: String, message: Data?) {
    recordOutbound(channel: channel, message: message)
  }

  func send(
    onChannel channel: String,
    message: Data?,
    binaryReply callback: FlutterBinaryReply?
  ) {
    recordOutbound(channel: channel, message: message)
    // A method-channel push is fire-and-forget; answer with an empty success
    // envelope like a live Dart isolate so no missing-plugin reply is produced.
    callback?(codec.encodeSuccessEnvelope(nil))
  }

  func setMessageHandlerOnChannel(
    _ channel: String,
    binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection {
    installedChannels.append(channel)
    self.handler = handler
    return FlutterBinaryMessengerConnection(installedChannels.count)
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}

  func calls(_ method: String) -> [RecordedOutboundCall] {
    outbound.filter { $0.method == method }
  }

  private func recordOutbound(channel: String, message: Data?) {
    guard let message else { return }
    let call = codec.decodeMethodCall(message)
    outbound.append(
      RecordedOutboundCall(
        channel: channel,
        method: call.method,
        arguments: call.arguments,
        onMainThread: Thread.isMainThread
      )
    )
  }

  func invoke(_ method: String, arguments: Any?) -> ChannelReply {
    let codec = FlutterStandardMethodCodec.sharedInstance()
    guard let handler else { return .noHandler }
    let message = codec.encode(
      FlutterMethodCall(methodName: method, arguments: arguments)
    )
    var replyData: Data?
    var replied = false
    handler(message) { data in
      replied = true
      replyData = data
    }
    guard replied else { return .noReply }
    guard let replyData else { return .notImplemented }
    return .value(codec.decodeEnvelope(replyData))
  }
}

/// In-memory `WindowPreferencesStoring`; every window test injects this so the
/// developer's real `UserDefaults` cache is never read or written.
private final class RecordingPreferencesStore: WindowPreferencesStoring {
  private(set) var preferences: WindowPreferences
  private(set) var updates: [WindowPreferences] = []

  init(preferences: WindowPreferences = .defaults) {
    self.preferences = preferences
  }

  func update(_ preferences: WindowPreferences) {
    self.preferences = preferences
    updates.append(preferences)
  }
}

/// `NSWindow` whose visibility can be forced without ordering a real window on
/// screen. The controller only branches on `isVisible`.
private final class VisibilityWindow: NSWindow {
  var forcedVisible = false
  var forcedMiniaturized = false

  override var isVisible: Bool {
    forcedVisible
  }

  override var isMiniaturized: Bool {
    forcedMiniaturized
  }
}

/// Native truth tables for the window-behaviour contract: defaults, close
/// action, launch visibility, the single allowed initial show, the injected
/// UserDefaults cache, and the `soundcore/window` payload validation. No test
/// clicks the real close button or terminates the app-hosted test process.
final class WindowPreferencePolicyTests: XCTestCase {

  // MARK: - Helpers

  private func makeWindow(
    visible: Bool = false,
    miniaturized: Bool = false
  ) -> VisibilityWindow {
    let window = VisibilityWindow(
      contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    // Programmatic windows default to releasedWhenClosed=true; closing one
    // under ARC over-releases it. Keep the window ARC-owned and only take it
    // off screen during teardown.
    window.isReleasedWhenClosed = false
    window.forcedVisible = visible
    window.forcedMiniaturized = miniaturized
    addTeardownBlock {
      window.orderOut(nil)
    }
    return window
  }

  private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    let name = "soundcore.tests.window.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    addTeardownBlock {
      defaults.removePersistentDomain(forName: name)
    }
    return (defaults, name)
  }

  private func assertSuccessNil(
    _ reply: ChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    switch reply {
    case .value(let value):
      XCTAssertTrue(
        value == nil || value is NSNull,
        "expected a nil method result, got \(String(describing: value))",
        file: file,
        line: line
      )
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a success reply, got \(reply)", file: file, line: line)
    }
  }

  private func assertVisibilityPayload(
    _ arguments: Any?,
    expected: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let payload = arguments as? [String: Any] else {
      XCTFail(
        "expected a visibility dictionary, got \(String(describing: arguments))",
        file: file,
        line: line
      )
      return
    }
    XCTAssertEqual(
      payload.count,
      1,
      "the visibility payload must carry only the visible key",
      file: file,
      line: line
    )
    XCTAssertEqual(
      payload["visible"] as? Bool,
      expected,
      "expected visible=\(expected)",
      file: file,
      line: line
    )
  }

  private func queryVisibility(
    _ messenger: TestBinaryMessenger,
    file: StaticString = #filePath,
    line: UInt = #line
  ) -> Any? {
    guard
      case .value(let value) = messenger.invoke(
        WindowPreferencesChannel.mainWindowVisibleMethod,
        arguments: nil
      )
    else {
      XCTFail(
        "mainWindowVisible must reply with a value dictionary",
        file: file,
        line: line
      )
      return nil
    }
    return value
  }

  private func drainMainQueue(_ interval: TimeInterval = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(interval))
  }

  private func postWindowNotification(
    _ name: Notification.Name,
    object: Any?
  ) {
    NotificationCenter.default.post(name: name, object: object)
  }

  private func assertVisibilityPush(
    _ pushes: [RecordedOutboundCall],
    at index: Int,
    expected: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard index < pushes.count else {
      XCTFail(
        "expected a visibility push at index \(index), got \(pushes.count)",
        file: file,
        line: line
      )
      return
    }
    XCTAssertEqual(
      pushes[index].channel,
      WindowPreferencesChannel.channelName,
      file: file,
      line: line
    )
    assertVisibilityPayload(
      pushes[index].arguments,
      expected: expected,
      file: file,
      line: line
    )
  }

  // MARK: - Pure policy

  func testDefaultsPreserveShowWindowAndHideOnClose() {
    XCTAssertEqual(
      WindowPreferences.defaults,
      WindowPreferences(silentStart: false, hideOnClose: true)
    )
    XCTAssertTrue(
      WindowPreferencePolicy.shouldShowWindowAtLaunch(.defaults)
    )
    XCTAssertEqual(
      WindowPreferencePolicy.closeAction(for: .defaults),
      .hide
    )
  }

  func testCloseActionMapsHideOnCloseToHideOrQuit() {
    XCTAssertEqual(
      WindowPreferencePolicy.closeAction(
        for: WindowPreferences(silentStart: false, hideOnClose: true)
      ),
      .hide
    )
    XCTAssertEqual(
      WindowPreferencePolicy.closeAction(
        for: WindowPreferences(silentStart: false, hideOnClose: false)
      ),
      .quit
    )
    // Silent start and close-to-tray are independent preferences.
    XCTAssertEqual(
      WindowPreferencePolicy.closeAction(
        for: WindowPreferences(silentStart: true, hideOnClose: true)
      ),
      .hide
    )
    XCTAssertEqual(
      WindowPreferencePolicy.closeAction(
        for: WindowPreferences(silentStart: true, hideOnClose: false)
      ),
      .quit
    )
  }

  func testSilentStartSuppressesTheLaunchWindow() {
    XCTAssertTrue(
      WindowPreferencePolicy.shouldShowWindowAtLaunch(
        WindowPreferences(silentStart: false, hideOnClose: true)
      )
    )
    XCTAssertTrue(
      WindowPreferencePolicy.shouldShowWindowAtLaunch(
        WindowPreferences(silentStart: false, hideOnClose: false)
      )
    )
    XCTAssertFalse(
      WindowPreferencePolicy.shouldShowWindowAtLaunch(
        WindowPreferences(silentStart: true, hideOnClose: true)
      )
    )
    XCTAssertFalse(
      WindowPreferencePolicy.shouldShowWindowAtLaunch(
        WindowPreferences(silentStart: true, hideOnClose: false)
      )
    )
  }

  func testInitialApplyShowTruthTable() {
    for silentStart in [false, true] {
      for windowVisible in [false, true] {
        for userHiddenThisLaunch in [false, true] {
          for initialAlreadyApplied in [false, true] {
            let expected = !silentStart
              && !windowVisible
              && !userHiddenThisLaunch
              && !initialAlreadyApplied
            let actual = WindowPreferencePolicy.shouldShowOnInitialApply(
              WindowPreferences(
                silentStart: silentStart,
                hideOnClose: true
              ),
              windowVisible: windowVisible,
              userHiddenThisLaunch: userHiddenThisLaunch,
              initialAlreadyApplied: initialAlreadyApplied
            )
            XCTAssertEqual(
              actual,
              expected,
              "silent=\(silentStart) visible=\(windowVisible) "
                + "hidden=\(userHiddenThisLaunch) applied=\(initialAlreadyApplied)"
            )
          }
        }
      }
    }
  }

  // MARK: - UserDefaults cache

  func testCacheKeysStayOutsideTheFrameAutosaveKey() {
    XCTAssertEqual(
      WindowPreferencesStore.silentStartKey,
      "soundcore.window.silentStart"
    )
    XCTAssertEqual(
      WindowPreferencesStore.hideOnCloseKey,
      "soundcore.window.hideOnClose"
    )
    XCTAssertNotEqual(
      WindowPreferencesStore.silentStartKey,
      "soundcore.workbench.b1"
    )
  }

  func testStoreDefaultsWhenBothKeysAreMissing() throws {
    let (defaults, _) = try makeIsolatedDefaults()
    let store = WindowPreferencesStore(defaults: defaults)

    XCTAssertNil(defaults.object(forKey: WindowPreferencesStore.silentStartKey))
    XCTAssertNil(defaults.object(forKey: WindowPreferencesStore.hideOnCloseKey))
    // The documented upgrade path: an existing user with no cache keeps the
    // visible window and hide-on-close behaviour. `bool(forKey:)` would have
    // turned the missing hideOnClose key into quit-on-close.
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: false, hideOnClose: true)
    )
  }

  func testStoreReadsEachKeyIndependentlyAndHonoursExplicitFalse() throws {
    let (defaults, _) = try makeIsolatedDefaults()
    let store = WindowPreferencesStore(defaults: defaults)

    defaults.set(false, forKey: WindowPreferencesStore.hideOnCloseKey)
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: false, hideOnClose: false)
    )

    defaults.removeObject(forKey: WindowPreferencesStore.hideOnCloseKey)
    defaults.set(true, forKey: WindowPreferencesStore.silentStartKey)
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: true, hideOnClose: true)
    )
  }

  func testStoreUpdateRoundTripsBothValues() throws {
    let (defaults, _) = try makeIsolatedDefaults()
    let store = WindowPreferencesStore(defaults: defaults)

    store.update(WindowPreferences(silentStart: true, hideOnClose: false))
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: true, hideOnClose: false)
    )
    XCTAssertEqual(
      defaults.object(forKey: WindowPreferencesStore.silentStartKey) as? Bool,
      true
    )
    XCTAssertEqual(
      defaults.object(forKey: WindowPreferencesStore.hideOnCloseKey) as? Bool,
      false
    )

    store.update(.defaults)
    XCTAssertEqual(store.preferences, .defaults)
  }

  // MARK: - First-launch window centering

  /// AppKit autosaves a window frame under `NSWindow Frame <name>`. The
  /// centering decision must read that key instead of trusting
  /// `setFrameAutosaveName`, which reports success even on the very first
  /// launch when no frame has ever been saved.
  func testWorkbenchAutosaveNameMatchesTheAppKitFrameKey() {
    XCTAssertEqual(
      WorkbenchWindowFramePolicy.autosaveName,
      "soundcore.workbench.b1"
    )
    XCTAssertEqual(
      WorkbenchWindowFramePolicy.autosaveDefaultsKey,
      "NSWindow Frame soundcore.workbench.b1"
    )
  }

  func testOnlyAWindowWithoutASavedFrameIsCentered() {
    XCTAssertTrue(WorkbenchWindowFramePolicy.shouldCenter(savedFrame: nil))
    XCTAssertFalse(
      WorkbenchWindowFramePolicy.shouldCenter(
        savedFrame: "40 40 1180 760 0 0 1440 900 "
      ),
      "a restored frame must never be replaced by the screen center"
    )
  }

  func testSavedFrameIsReadFromTheInjectedDefaults() throws {
    let (defaults, _) = try makeIsolatedDefaults()
    XCTAssertNil(WorkbenchWindowFramePolicy.savedFrame(in: defaults))
    XCTAssertTrue(
      WorkbenchWindowFramePolicy.shouldCenter(
        savedFrame: WorkbenchWindowFramePolicy.savedFrame(in: defaults)
      ),
      "the first launch has no frame to restore"
    )

    let frame = "40 40 1180 760 0 0 1440 900 "
    defaults.set(frame, forKey: WorkbenchWindowFramePolicy.autosaveDefaultsKey)
    XCTAssertEqual(WorkbenchWindowFramePolicy.savedFrame(in: defaults), frame)
    XCTAssertFalse(
      WorkbenchWindowFramePolicy.shouldCenter(
        savedFrame: WorkbenchWindowFramePolicy.savedFrame(in: defaults)
      )
    )
  }

  // MARK: - Visible-frame recovery and first-launch size

  /// A window that is already fully on a connected screen must keep its exact
  /// frame; re-centering it on every show would fight the user's placement.
  func testAFullyVisibleFrameNeedsNoAdjustment() {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = NSRect(x: 100, y: 100, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(frame, visibleFrames: [screen])
    )
  }

  /// A frame remembered from an external display that is no longer connected
  /// has no intersection with any current screen. It must come back fully
  /// inside the main visible frame, centered and with its size preserved.
  func testAFrameOnADisconnectedDisplayComesBackToTheMainScreen() throws {
    let main = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let disconnected = NSRect(x: 3000, y: 200, width: 1180, height: 760)
    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(disconnected, visibleFrames: [main])
    )
    XCTAssertTrue(
      main.contains(adjusted),
      "the recovered frame must be fully inside the visible area"
    )
    XCTAssertEqual(adjusted.width, disconnected.width)
    XCTAssertEqual(adjusted.height, disconnected.height)
    XCTAssertEqual(adjusted.midX, main.midX, accuracy: 1)
    XCTAssertEqual(adjusted.midY, main.midY, accuracy: 1)
  }

  /// A one-point overlap is not "enough" intersection: the title bar and most
  /// of the window are unreachable, so the window must be brought back.
  func testASliverOfVisibilityIsNotEnough() throws {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let sliver = NSRect(
      x: screen.maxX - 1,
      y: 200,
      width: 1180,
      height: 760
    )
    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(sliver, visibleFrames: [screen])
    )
    XCTAssertTrue(screen.contains(adjusted))
  }

  /// A frame remembered from a larger, now-disconnected display can be bigger
  /// than the current visible area; bringing it back must also shrink it so
  /// no edge stays unreachable.
  func testAnOversizedOffscreenFrameIsBroughtBackAndShrunk() throws {
    let screen = NSRect(x: 0, y: 0, width: 1024, height: 700)
    let oversized = NSRect(x: 3000, y: 200, width: 2000, height: 1500)
    let adjusted = try XCTUnwrap(
      WindowPreferencePolicy.adjustedFrame(oversized, visibleFrames: [screen])
    )
    XCTAssertTrue(screen.contains(adjusted))
    XCTAssertLessThanOrEqual(adjusted.width, screen.width)
    XCTAssertLessThanOrEqual(adjusted.height, screen.height)
    XCTAssertGreaterThan(adjusted.width, 0)
    XCTAssertGreaterThan(adjusted.height, 0)
  }

  /// With more than one connected screen, a frame that already sits on the
  /// secondary screen is valid and must not be pulled to the main one.
  func testAFrameOnAConnectedSecondaryScreenIsKept() {
    let main = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let external = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
    let frame = NSRect(x: 1500, y: 100, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(
        frame,
        visibleFrames: [main, external]
      )
    )
  }

  /// Without any readable screen the recovery must fail open: leave the frame
  /// untouched instead of moving it to an invented origin.
  func testNoKnownScreenLeavesTheFrameAlone() {
    let frame = NSRect(x: 3000, y: 200, width: 1180, height: 760)
    XCTAssertNil(
      WindowPreferencePolicy.adjustedFrame(frame, visibleFrames: [])
    )
  }

  /// The first-launch default (1180×760) must fit a small built-in display.
  func testFirstLaunchContentSizeIsLimitedToASmallScreen() {
    let screen = NSRect(x: 0, y: 0, width: 1024, height: 700)
    let desired = NSSize(width: 1180, height: 760)
    let fitted = WorkbenchWindowFramePolicy.fittedContentSize(
      desired,
      visibleFrame: screen
    )
    XCTAssertLessThanOrEqual(fitted.width, screen.width)
    XCTAssertLessThanOrEqual(fitted.height, screen.height)
    XCTAssertGreaterThan(fitted.width, 0)
    XCTAssertGreaterThan(fitted.height, 0)
  }

  func testFirstLaunchContentSizeIsUnchangedWhenItAlreadyFits() {
    let desired = NSSize(width: 1180, height: 760)
    XCTAssertEqual(
      WorkbenchWindowFramePolicy.fittedContentSize(
        desired,
        visibleFrame: NSRect(x: 0, y: 0, width: 1600, height: 1000)
      ),
      desired
    )
    XCTAssertEqual(
      WorkbenchWindowFramePolicy.fittedContentSize(desired, visibleFrame: nil),
      desired,
      "no readable screen must not shrink the default size"
    )
  }

  // MARK: - Controller

  func testNonInitialApplyOnlyRefreshesTheCache() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }

    XCTAssertFalse(
      controller.apply(
        silentStart: true,
        hideOnClose: false,
        initial: false
      )
    )
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: true, hideOnClose: false)
    )
    XCTAssertEqual(store.updates.count, 1)
    XCTAssertEqual(showCount, 0)
    XCTAssertFalse(controller.initialApplyHandled)
  }

  func testNonInitialApplyDoesNotConsumeTheOneInitialShow() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }

    _ = controller.apply(silentStart: true, hideOnClose: true, initial: false)
    XCTAssertFalse(controller.initialApplyHandled)

    XCTAssertTrue(
      controller.apply(silentStart: false, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 1)
    XCTAssertTrue(controller.initialApplyHandled)
  }

  func testInitialApplyShowsTheHiddenWindowOnlyOnce() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }

    XCTAssertTrue(
      controller.apply(silentStart: false, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 1)
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: false, hideOnClose: true)
    )
    XCTAssertTrue(controller.initialApplyHandled)

    XCTAssertFalse(
      controller.apply(silentStart: false, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 1)
  }

  func testInitialApplyRespectsSilentStart() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }

    XCTAssertFalse(
      controller.apply(silentStart: true, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 0)
    XCTAssertEqual(store.preferences.silentStart, true)
    XCTAssertTrue(controller.initialApplyHandled)
  }

  func testInitialApplyDoesNotShowAfterTheUserClosedTheWindow() {
    let session = WindowSessionState()
    session.markUserHidden()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: RecordingPreferencesStore(),
      session: session
    ) { _ in
      showCount += 1
    }

    XCTAssertFalse(
      controller.apply(silentStart: false, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 0)
  }

  func testInitialApplySkipsAnAlreadyVisibleWindow() {
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(visible: true),
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }

    XCTAssertFalse(
      controller.apply(silentStart: false, hideOnClose: true, initial: true)
    )
    XCTAssertEqual(showCount, 0)
  }

  func testInitialApplyNeverHidesAVisibleWindow() {
    let window = makeWindow(visible: true)
    let store = RecordingPreferencesStore()
    let controller = WindowPreferencesController(
      window: window,
      store: store,
      session: WindowSessionState()
    ) { _ in }

    // Dart may learn the persisted "silent" value only after launch. The
    // initial apply must update the cache without hiding the window it can
    // currently see; the next launch is what honours silent start.
    XCTAssertFalse(
      controller.apply(silentStart: true, hideOnClose: true, initial: true)
    )
    XCTAssertTrue(window.isVisible)
    XCTAssertEqual(store.preferences.silentStart, true)
  }

  func testSessionStateTracksAUserHideForThisLaunch() {
    let session = WindowSessionState()
    XCTAssertFalse(session.userHiddenThisLaunch)
    session.markUserHidden()
    XCTAssertTrue(session.userHiddenThisLaunch)
  }

  // MARK: - MethodChannel payloads

  func testWindowChannelInstallsTheExpectedName() {
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(
      controller: WindowPreferencesController(
        window: makeWindow(),
        store: RecordingPreferencesStore(),
        session: WindowSessionState()
      ) { _ in }
    )
    channel.install(messenger: messenger)

    XCTAssertEqual(
      messenger.installedChannels,
      [WindowPreferencesChannel.channelName]
    )
    XCTAssertEqual(WindowPreferencesChannel.channelName, "soundcore/window")
    XCTAssertEqual(
      WindowPreferencesChannel.applyMethod,
      "applyWindowPreferences"
    )
  }

  func testWindowChannelAppliesAValidNonInitialPayload() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    let reply = messenger.invoke(
      WindowPreferencesChannel.applyMethod,
      arguments: [
        "silentStart": true,
        "hideOnClose": false,
        "initial": false,
      ]
    )
    assertSuccessNil(reply)
    XCTAssertEqual(
      store.preferences,
      WindowPreferences(silentStart: true, hideOnClose: false)
    )
    XCTAssertEqual(store.updates.count, 1)
    XCTAssertEqual(showCount, 0)
    XCTAssertFalse(controller.initialApplyHandled)
  }

  func testWindowChannelIgnoresMalformedPayloadsAsAWhole() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    let malformedArguments: [Any?] = [
      nil,
      "not-a-dictionary",
      ["silentStart": true],
      ["hideOnClose": false],
      ["silentStart": "true", "hideOnClose": false],
      ["silentStart": true, "hideOnClose": "false"],
    ]

    for arguments in malformedArguments {
      assertSuccessNil(
        messenger.invoke(
          WindowPreferencesChannel.applyMethod,
          arguments: arguments
        )
      )
      XCTAssertEqual(store.preferences, .defaults)
      XCTAssertEqual(store.updates.count, 0)
      XCTAssertEqual(showCount, 0)
      XCTAssertFalse(controller.initialApplyHandled)
    }
  }

  func testWindowChannelTreatsAnInvalidInitialFlagAsNonInitial() {
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    assertSuccessNil(
      messenger.invoke(
        WindowPreferencesChannel.applyMethod,
        arguments: [
          "silentStart": false,
          "hideOnClose": true,
          "initial": "yes",
        ]
      )
    )
    XCTAssertEqual(store.preferences, .defaults)
    XCTAssertEqual(showCount, 0)
    XCTAssertFalse(controller.initialApplyHandled)
  }

  func testWindowChannelShowsTheWindowOnTheFirstValidInitialApplyOnly() {
    var showCount = 0
    let controller = WindowPreferencesController(
      window: makeWindow(),
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    let arguments: [String: Any] = [
      "silentStart": false,
      "hideOnClose": true,
      "initial": true,
    ]
    assertSuccessNil(
      messenger.invoke(
        WindowPreferencesChannel.applyMethod,
        arguments: arguments
      )
    )
    XCTAssertEqual(showCount, 1)

    assertSuccessNil(
      messenger.invoke(
        WindowPreferencesChannel.applyMethod,
        arguments: arguments
      )
    )
    XCTAssertEqual(showCount, 1)
  }

  func testWindowChannelRejectsUnknownMethods() {
    let channel = WindowPreferencesChannel(
      controller: WindowPreferencesController(
        window: makeWindow(),
        store: RecordingPreferencesStore(),
        session: WindowSessionState()
      ) { _ in }
    )
    let messenger = TestBinaryMessenger()
    channel.install(messenger: messenger)

    guard
      case .notImplemented = messenger.invoke("unknown", arguments: nil)
    else {
      return XCTFail(
        "unknown methods must reply with FlutterMethodNotImplemented"
      )
    }
  }

  // MARK: - Main window visibility signal

  func testMainWindowVisibilityPolicyTruthTable() {
    for isVisible in [false, true] {
      for isMiniaturized in [false, true] {
        XCTAssertEqual(
          WindowPreferencePolicy.isMainWindowVisible(
            isVisible: isVisible,
            isMiniaturized: isMiniaturized
          ),
          isVisible && !isMiniaturized,
          "isVisible=\(isVisible) isMiniaturized=\(isMiniaturized)"
        )
      }
    }
  }

  func testControllerDerivesMainWindowVisibilityFromTheWindow() {
    let window = makeWindow(visible: false)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }

    XCTAssertTrue(controller.mainWindow === window)
    XCTAssertFalse(controller.isMainWindowVisible)

    window.forcedVisible = true
    XCTAssertTrue(controller.isMainWindowVisible)

    window.forcedMiniaturized = true
    XCTAssertFalse(controller.isMainWindowVisible)

    window.forcedMiniaturized = false
    XCTAssertTrue(controller.isMainWindowVisible)

    window.forcedVisible = false
    XCTAssertFalse(controller.isMainWindowVisible)
  }

  func testControllerWithoutALiveWindowReportsInvisible() {
    var controller: WindowPreferencesController?
    autoreleasepool {
      let window = VisibilityWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      window.forcedVisible = true
      controller = WindowPreferencesController(
        window: window,
        store: RecordingPreferencesStore(),
        session: WindowSessionState()
      ) { _ in }
      XCTAssertTrue(controller?.mainWindow === window)
      XCTAssertTrue(controller?.isMainWindowVisible == true)
      window.close()
    }
    XCTAssertNil(controller?.mainWindow)
    XCTAssertFalse(controller?.isMainWindowVisible ?? true)
  }

  func testMainWindowVisibleQueryReportsTheLiveWindowState() {
    let window = makeWindow(visible: false)
    let store = RecordingPreferencesStore()
    var showCount = 0
    let controller = WindowPreferencesController(
      window: window,
      store: store,
      session: WindowSessionState()
    ) { _ in
      showCount += 1
    }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    XCTAssertEqual(
      WindowPreferencesChannel.mainWindowVisibleMethod,
      "mainWindowVisible"
    )
    XCTAssertEqual(
      WindowPreferencesChannel.visibilityChangedEvent,
      "windowVisibilityChanged"
    )

    assertVisibilityPayload(queryVisibility(messenger), expected: false)

    window.forcedVisible = true
    assertVisibilityPayload(queryVisibility(messenger), expected: true)

    window.forcedMiniaturized = true
    assertVisibilityPayload(queryVisibility(messenger), expected: false)

    window.forcedMiniaturized = false
    window.forcedVisible = false
    assertVisibilityPayload(queryVisibility(messenger), expected: false)

    XCTAssertEqual(store.updates.count, 0)
    XCTAssertEqual(showCount, 0)

    guard
      case .notImplemented = messenger.invoke(
        WindowPreferencesChannel.visibilityChangedEvent,
        arguments: ["visible": true]
      )
    else {
      return XCTFail(
        "the push event name must still be an unknown inbound method"
      )
    }
  }

  func testWindowVisibilityPushStartsAfterTheFirstQueryAndDeduplicates() {
    let window = makeWindow(visible: false)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)

    // Before Dart's first query nothing may be pushed.
    channel.publishMainWindowVisibility()
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    drainMainQueue()
    XCTAssertTrue(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).isEmpty
    )

    // The first query sets the baseline without echoing it as a push.
    assertVisibilityPayload(queryVisibility(messenger), expected: false)
    drainMainQueue()
    XCTAssertTrue(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).isEmpty
    )

    channel.publishMainWindowVisibility()
    drainMainQueue()
    XCTAssertTrue(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).isEmpty,
      "the same visibility must not be pushed twice"
    )

    window.forcedVisible = true
    channel.publishMainWindowVisibility()
    drainMainQueue()
    var pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 1)
    assertVisibilityPush(pushes, at: 0, expected: true)

    channel.publishMainWindowVisibility()
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).count,
      1
    )

    window.forcedMiniaturized = true
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    drainMainQueue()
    pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 2)
    assertVisibilityPush(pushes, at: 1, expected: false)

    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).count,
      2
    )

    window.forcedMiniaturized = false
    postWindowNotification(
      NSWindow.didDeminiaturizeNotification,
      object: window
    )
    drainMainQueue()
    pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 3)
    assertVisibilityPush(pushes, at: 2, expected: true)

    postWindowNotification(
      NSWindow.didDeminiaturizeNotification,
      object: window
    )
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).count,
      3
    )

    window.forcedVisible = false
    channel.publishMainWindowVisibility()
    drainMainQueue()
    pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 4)
    assertVisibilityPush(pushes, at: 3, expected: false)
    XCTAssertEqual(
      Set(pushes.map { $0.channel }),
      Set([WindowPreferencesChannel.channelName])
    )
  }

  func testWindowVisibilityObserversOnlyListenToTheReferencedWindow() {
    let window = makeWindow(visible: true)
    let other = makeWindow(visible: false)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)
    assertVisibilityPayload(queryVisibility(messenger), expected: true)

    window.forcedMiniaturized = true
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: other
    )
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: nil
    )
    postWindowNotification(
      NSWindow.didDeminiaturizeNotification,
      object: nil
    )
    drainMainQueue()
    XCTAssertTrue(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).isEmpty,
      "observers must be scoped to the main window, never object: nil"
    )

    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    drainMainQueue()
    let pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 1)
    assertVisibilityPayload(pushes.first?.arguments, expected: false)
  }

  func testRepeatedInstallDoesNotStackVisibilityObservers() {
    let window = makeWindow(visible: true)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)
    channel.install(messenger: messenger)
    assertVisibilityPayload(queryVisibility(messenger), expected: true)

    window.forcedMiniaturized = true
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    drainMainQueue()
    let pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(
      pushes.count,
      1,
      "repeated install must replace observers instead of stacking them"
    )
    assertVisibilityPayload(pushes.first?.arguments, expected: false)
  }

  func testChannelDeinitRemovesObserversWithoutRetainCycles() {
    let window = makeWindow(visible: true)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }
    let messenger = TestBinaryMessenger()
    weak var weakChannel: WindowPreferencesChannel?
    var channel: WindowPreferencesChannel? = WindowPreferencesChannel(
      controller: controller
    )
    weakChannel = channel
    channel?.install(messenger: messenger)
    assertVisibilityPayload(queryVisibility(messenger), expected: true)

    window.forcedVisible = false
    channel?.publishMainWindowVisibility()
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).count,
      1
    )

    channel = nil
    XCTAssertNil(
      weakChannel,
      "the channel must be released once its owner drops the last reference"
    )

    window.forcedVisible = true
    postWindowNotification(
      NSWindow.didMiniaturizeNotification,
      object: window
    )
    postWindowNotification(
      NSWindow.didDeminiaturizeNotification,
      object: window
    )
    drainMainQueue()
    XCTAssertEqual(
      messenger.calls(WindowPreferencesChannel.visibilityChangedEvent).count,
      1
    )
  }

  func testPublishingVisibilityFromABackgroundThreadDeliversOnMain() {
    let window = makeWindow(visible: false)
    let controller = WindowPreferencesController(
      window: window,
      store: RecordingPreferencesStore(),
      session: WindowSessionState()
    ) { _ in }
    let messenger = TestBinaryMessenger()
    let channel = WindowPreferencesChannel(controller: controller)
    channel.install(messenger: messenger)
    assertVisibilityPayload(queryVisibility(messenger), expected: false)

    window.forcedVisible = true
    let published = expectation(description: "background publish")
    DispatchQueue.global(qos: .userInitiated).async {
      channel.publishMainWindowVisibility()
      published.fulfill()
    }
    wait(for: [published], timeout: 2)
    drainMainQueue()

    let pushes = messenger.calls(WindowPreferencesChannel.visibilityChangedEvent)
    XCTAssertEqual(pushes.count, 1)
    assertVisibilityPayload(pushes.first?.arguments, expected: true)
    XCTAssertEqual(pushes.first?.onMainThread, true)
  }

  // MARK: - Window drag, titlebar double-click, off-screen recovery & fullscreen close

  func testTitlebarDoubleClickPolicyTruthTable() {
    XCTAssertEqual(
      WindowPreferencePolicy.titlebarDoubleClickAction(for: "None"),
      .none
    )
    XCTAssertEqual(
      WindowPreferencePolicy.titlebarDoubleClickAction(for: "Minimize"),
      .minimize
    )
    XCTAssertEqual(
      WindowPreferencePolicy.titlebarDoubleClickAction(for: "Maximize"),
      .zoom
    )
    XCTAssertEqual(
      WindowPreferencePolicy.titlebarDoubleClickAction(for: nil),
      .zoom
    )
    XCTAssertEqual(
      WindowPreferencePolicy.titlebarDoubleClickAction(for: "Unknown"),
      .zoom
    )
  }

  func testTitlebarDoubleClickChannelRespectsSystemPreference() throws {
    let (defaults, _) = try makeIsolatedDefaults()
    let window = makeWindow(visible: true)
    var miniaturizeCount = 0
    var zoomCount = 0
    let channel = WindowPreferencesChannel(
      controller: WindowPreferencesController(
        window: window,
        store: RecordingPreferencesStore(),
        session: WindowSessionState()
      ) { _ in },
      doubleClickDefaults: defaults,
      performWindowMiniaturize: { target in
        XCTAssertTrue(target === window)
        miniaturizeCount += 1
      },
      performWindowZoom: { target in
        XCTAssertTrue(target === window)
        zoomCount += 1
      }
    )
    let messenger = TestBinaryMessenger()
    channel.install(messenger: messenger)

    XCTAssertEqual(
      WindowPreferencesChannel.titlebarDoubleClickMethod,
      "titlebarDoubleClick"
    )
    XCTAssertEqual(
      WindowPreferencesChannel.startWindowDragMethod,
      "startWindowDrag"
    )

    // Unset preference defaults to zoom.
    guard case .value(let defaultReply) = messenger.invoke(
      WindowPreferencesChannel.titlebarDoubleClickMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply for titlebarDoubleClick")
    }
    XCTAssertEqual(defaultReply as? Bool, true)
    XCTAssertEqual(zoomCount, 1)
    XCTAssertEqual(miniaturizeCount, 0)

    // "Minimize" calls performMiniaturize.
    defaults.set(
      "Minimize",
      forKey: WindowPreferencesChannel.doubleClickActionDefaultsKey
    )
    guard case .value(let minReply) = messenger.invoke(
      WindowPreferencesChannel.titlebarDoubleClickMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply for Minimize")
    }
    XCTAssertEqual(minReply as? Bool, true)
    XCTAssertEqual(miniaturizeCount, 1)
    XCTAssertEqual(zoomCount, 1)

    // "None" replies false and triggers neither action.
    defaults.set(
      "None",
      forKey: WindowPreferencesChannel.doubleClickActionDefaultsKey
    )
    guard case .value(let noneReply) = messenger.invoke(
      WindowPreferencesChannel.titlebarDoubleClickMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply for None")
    }
    XCTAssertEqual(noneReply as? Bool, false)
    XCTAssertEqual(miniaturizeCount, 1)
    XCTAssertEqual(zoomCount, 1)

    // "Maximize" calls performZoom.
    defaults.set(
      "Maximize",
      forKey: WindowPreferencesChannel.doubleClickActionDefaultsKey
    )
    guard case .value(let maxReply) = messenger.invoke(
      WindowPreferencesChannel.titlebarDoubleClickMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply for Maximize")
    }
    XCTAssertEqual(maxReply as? Bool, true)
    XCTAssertEqual(zoomCount, 2)
    XCTAssertEqual(miniaturizeCount, 1)
  }

  func testStartWindowDragChannelRequiresCurrentEvent() throws {
    let window = makeWindow(visible: true)
    var currentEvent: NSEvent?
    var draggedEvents: [NSEvent] = []
    let channel = WindowPreferencesChannel(
      controller: WindowPreferencesController(
        window: window,
        store: RecordingPreferencesStore(),
        session: WindowSessionState()
      ) { _ in },
      currentEventProvider: { currentEvent },
      performWindowDrag: { target, event in
        XCTAssertTrue(target === window)
        draggedEvents.append(event)
      }
    )
    let messenger = TestBinaryMessenger()
    channel.install(messenger: messenger)

    guard case .value(let noEventReply) = messenger.invoke(
      WindowPreferencesChannel.startWindowDragMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply when currentEvent is nil")
    }
    XCTAssertEqual(noEventReply as? Bool, false)
    XCTAssertTrue(draggedEvents.isEmpty)

    let syntheticEvent = try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .leftMouseDown,
        location: NSPoint(x: 120, y: 180),
        modifierFlags: [],
        timestamp: 0,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: 1
      )
    )
    currentEvent = syntheticEvent
    guard case .value(let dragReply) = messenger.invoke(
      WindowPreferencesChannel.startWindowDragMethod,
      arguments: nil
    ) else {
      return XCTFail("expected bool reply when currentEvent is present")
    }
    XCTAssertEqual(dragReply as? Bool, true)
    XCTAssertEqual(draggedEvents.count, 1)
    XCTAssertTrue(draggedEvents.first === syntheticEvent)
  }

  func testOrderFrontRecoversOffScreenFrameBeforeOrderingFront() {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let window = makeWindow(visible: false)
    window.setFrame(NSRect(x: 4000, y: 200, width: 400, height: 300), display: false)
    var activated = false

    WindowPreferencesController.orderFront(
      window,
      visibleFrames: [screen],
      activate: { activated = true }
    )

    XCTAssertTrue(activated)
    XCTAssertTrue(
      screen.contains(window.frame),
      "orderFront must bring an off-screen frame back onto a connected display"
    )
    XCTAssertEqual(window.frame.midX, screen.midX, accuracy: 1.0)
    XCTAssertEqual(window.frame.midY, screen.midY, accuracy: 1.0)

    // An already visible frame keeps its user placement untouched.
    let onScreenFrame = NSRect(x: 120, y: 140, width: 400, height: 300)
    window.setFrame(onScreenFrame, display: false)
    WindowPreferencesController.orderFront(
      window,
      visibleFrames: [screen],
      activate: {}
    )
    XCTAssertEqual(window.frame.origin.x, onScreenFrame.origin.x, accuracy: 1.0)
    XCTAssertEqual(window.frame.origin.y, onScreenFrame.origin.y, accuracy: 1.0)
  }

  func testFullscreenCloseExitsFullscreenBeforeOrderingOut() {
    final class TrackingMainFlutterWindow: MainFlutterWindow {
      var orderOutCount = 0
      override func orderOut(_ sender: Any?) {
        orderOutCount += 1
        super.orderOut(sender)
      }
    }

    let window = TrackingMainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    addTeardownBlock { window.orderOut(nil) }

    let store = RecordingPreferencesStore(
      preferences: WindowPreferences(silentStart: false, hideOnClose: true)
    )
    let session = WindowSessionState()
    var exitFullScreenCalls = 0
    window.preferencesStore = store
    window.windowSession = session
    window.fullScreenProvider = { true }
    window.exitFullScreenHandler = { exitFullScreenCalls += 1 }

    // Pure policy helper agrees on `.fullScreen` style mask.
    XCTAssertTrue(
      WindowPreferencePolicy.shouldExitFullScreenBeforeHiding(
        styleMask: [.titled, .fullScreen]
      )
    )
    XCTAssertFalse(
      WindowPreferencePolicy.shouldExitFullScreenBeforeHiding(
        styleMask: [.titled, .closable]
      )
    )

    // Closing while fullscreen in .hide mode exits fullscreen instead of
    // calling orderOut directly.
    window.performClose(nil)
    XCTAssertTrue(session.userHiddenThisLaunch)
    XCTAssertTrue(window.pendingHideAfterExitFullScreen)
    XCTAssertEqual(exitFullScreenCalls, 1)
    XCTAssertEqual(window.orderOutCount, 0)

    // A second close while exiting does not double-toggle fullscreen.
    window.performClose(nil)
    XCTAssertEqual(exitFullScreenCalls, 1)
    XCTAssertEqual(window.orderOutCount, 0)

    // An unrelated window's notification must be ignored.
    let otherWindow = makeWindow()
    postWindowNotification(
      NSWindow.didExitFullScreenNotification,
      object: otherWindow
    )
    XCTAssertTrue(window.pendingHideAfterExitFullScreen)
    XCTAssertEqual(window.orderOutCount, 0)

    // Once this window exits fullscreen, it orders out and clears the flag.
    postWindowNotification(
      NSWindow.didExitFullScreenNotification,
      object: window
    )
    XCTAssertFalse(window.pendingHideAfterExitFullScreen)
    XCTAssertEqual(window.orderOutCount, 1)

    // Reopening the window before didExitFullScreenNotification cancels the
    // deferred hide so the window stays visible.
    window.performClose(nil)
    XCTAssertTrue(window.pendingHideAfterExitFullScreen)
    XCTAssertEqual(exitFullScreenCalls, 2)
    window.makeKeyAndOrderFront(nil)
    XCTAssertFalse(window.pendingHideAfterExitFullScreen)
    postWindowNotification(
      NSWindow.didExitFullScreenNotification,
      object: window
    )
    XCTAssertEqual(
      window.orderOutCount,
      1,
      "reopening before fullscreen exit finishes must cancel deferred orderOut"
    )
  }
}
