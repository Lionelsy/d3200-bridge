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

/// Minimal `FlutterBinaryMessenger` that records the handler installed by
/// `FlutterMethodChannel.setMethodCallHandler` and lets a test invoke it with
/// a standard-codec-encoded `FlutterMethodCall`.
private final class TestBinaryMessenger: NSObject, FlutterBinaryMessenger {
  private(set) var handler: FlutterBinaryMessageHandler?
  private(set) var installedChannels: [String] = []

  func send(onChannel channel: String, message: Data?) {}

  func send(
    onChannel channel: String,
    message: Data?,
    binaryReply callback: FlutterBinaryReply?
  ) {}

  func setMessageHandlerOnChannel(
    _ channel: String,
    binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection {
    installedChannels.append(channel)
    self.handler = handler
    return FlutterBinaryMessengerConnection(installedChannels.count)
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}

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

  override var isVisible: Bool {
    forcedVisible
  }
}

/// Native truth tables for the window-behaviour contract: defaults, close
/// action, launch visibility, the single allowed initial show, the injected
/// UserDefaults cache, and the `soundcore/window` payload validation. No test
/// clicks the real close button or terminates the app-hosted test process.
final class WindowPreferencePolicyTests: XCTestCase {

  // MARK: - Helpers

  private func makeWindow(visible: Bool = false) -> VisibilityWindow {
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
}
