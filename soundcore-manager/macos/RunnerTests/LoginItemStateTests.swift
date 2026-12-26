import Cocoa
import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

/// Reply of the fake binary messenger: `.value` is a decoded method result,
/// `.notImplemented` is the nil reply that Flutter maps from
/// `FlutterMethodNotImplemented`.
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

/// `LoginItemServicing` fake. Every test in this file talks to this double;
/// no test constructs or calls `SystemLoginItemService.register/unregister`,
/// so the real `SMAppService` is never touched.
private final class FakeLoginItemService: LoginItemServicing {
  var availability: LoginItemAvailability = .available
  var state = LoginItemState(status: .notRegistered, detail: nil)
  var registerError: Error?
  var unregisterError: Error?
  var registerResultState: LoginItemState?
  var unregisterResultState: LoginItemState?
  var openSettingsResult = true

  private(set) var currentStateCalls = 0
  private(set) var registerCalls = 0
  private(set) var unregisterCalls = 0
  private(set) var openSettingsCalls = 0

  func currentState() -> LoginItemState {
    currentStateCalls += 1
    return state
  }

  func register() throws {
    registerCalls += 1
    if let registerError {
      throw registerError
    }
    if let registerResultState {
      state = registerResultState
    }
  }

  func unregister() throws {
    unregisterCalls += 1
    if let unregisterError {
      throw unregisterError
    }
    if let unregisterResultState {
      state = unregisterResultState
    }
  }

  func openSystemSettings() -> Bool {
    openSettingsCalls += 1
    return openSettingsResult
  }
}

/// Retains the production channel and the fake it was built with.
private final class LoginItemHarness {
  let service: FakeLoginItemService
  let messenger = TestBinaryMessenger()
  private let channel: LoginItemChannel

  init(_ service: FakeLoginItemService) {
    self.service = service
    channel = LoginItemChannel(service: service)
    channel.install(messenger: messenger)
  }

  func invoke(_ method: String, _ arguments: Any? = nil) -> ChannelReply {
    messenger.invoke(method, arguments: arguments)
  }
}

/// Native truth tables for `soundcore/loginItem`: the five-state wire
/// contract, the status/error mapping, and the channel's read-only/never-throw
/// behaviour. The protocol fake is the only backend; registering a real login
/// item would require calling `SystemLoginItemService`, which no test does.
final class LoginItemStateTests: XCTestCase {

  // MARK: - Helpers

  private func statePayload(
    _ reply: ChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) -> [String: Any]? {
    switch reply {
    case .value(let value):
      guard let payload = value as? [String: Any] else {
        XCTFail(
          "expected a status dictionary, got \(String(describing: value))",
          file: file,
          line: line
        )
        return nil
      }
      return payload
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a method result, got \(reply)", file: file, line: line)
      return nil
    }
  }

  private func flutterError(
    _ reply: ChannelReply,
    file: StaticString = #filePath,
    line: UInt = #line
  ) -> FlutterError? {
    switch reply {
    case .value(let value):
      guard let error = value as? FlutterError else {
        XCTFail(
          "expected a FlutterError, got \(String(describing: value))",
          file: file,
          line: line
        )
        return nil
      }
      return error
    case .notImplemented, .noReply, .noHandler:
      XCTFail("expected a FlutterError result, got \(reply)", file: file, line: line)
      return nil
    }
  }

  /// Errors from `SMAppService` carry the ServiceManagement domain. The
  /// numeric codes only mean something inside it, so the default mirrors what
  /// the system returns; `CustomDomain` cases prove a foreign error is not
  /// reinterpreted.
  private func error(
    _ code: Int,
    domain: String = "SMAppServiceErrorDomain"
  ) -> NSError {
    NSError(domain: domain, code: code)
  }

  // MARK: - Wire contract

  func testStatusRawValuesMatchTheDartContract() {
    XCTAssertEqual(LoginItemStatus.enabled.rawValue, "enabled")
    XCTAssertEqual(LoginItemStatus.requiresApproval.rawValue, "requiresApproval")
    XCTAssertEqual(LoginItemStatus.notRegistered.rawValue, "notRegistered")
    XCTAssertEqual(LoginItemStatus.unsupported.rawValue, "unsupported")
    XCTAssertEqual(LoginItemStatus.error.rawValue, "error")
  }

  func testStateDictionaryOmitsMissingOrEmptyDetail() {
    let enabled = LoginItemState(status: .enabled, detail: nil)
    XCTAssertEqual(enabled.dictionary.count, 1)
    XCTAssertEqual(enabled.dictionary["status"] as? String, "enabled")
    XCTAssertNil(enabled.dictionary["detail"])

    let empty = LoginItemState(status: .error, detail: "")
    XCTAssertNil(empty.dictionary["detail"])

    let detailed = LoginItemState(
      status: .requiresApproval,
      detail: LoginItemMessage.requiresApproval
    )
    XCTAssertEqual(detailed.dictionary.count, 2)
    XCTAssertEqual(
      detailed.dictionary["detail"] as? String,
      LoginItemMessage.requiresApproval
    )
  }

  func testOnlyEnabledAndRequiresApprovalCountAsOn() {
    XCTAssertTrue(LoginItemState(status: .enabled, detail: nil).isEnabled)
    XCTAssertTrue(LoginItemState(status: .requiresApproval, detail: nil).isEnabled)
    XCTAssertFalse(LoginItemState(status: .notRegistered, detail: nil).isEnabled)
    XCTAssertFalse(LoginItemState(status: .unsupported, detail: nil).isEnabled)
    XCTAssertFalse(LoginItemState(status: .error, detail: nil).isEnabled)
  }

  // MARK: - SMAppService.Status raw-value mapping

  func testStatusRawValueTable() {
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: 0), .notRegistered)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: 1), .enabled)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: 2), .requiresApproval)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: 3), .notRegistered)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: 4), .error)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: -1), .error)
    XCTAssertEqual(LoginItemStateMapper.status(forRawValue: Int.max), .error)
  }

  func testNotFoundRawValueIsRetryableNotRegistered() {
    // `SMAppService.Status.notFound` (3) means the registration is gone but
    // can be registered again. Mapping it to unsupported/error would leave the
    // settings switch permanently dead, so it must read as notRegistered.
    let state = LoginItemStateMapper.state(forRawValue: 3)
    XCTAssertEqual(state.status, .notRegistered)
    XCTAssertNil(state.detail)
    XCTAssertNotEqual(state.status, .unsupported)
    XCTAssertNotEqual(state.status, .error)
  }

  func testRequiresApprovalCarriesActionableDetail() {
    let state = LoginItemStateMapper.state(forRawValue: 2)
    XCTAssertEqual(state.status, .requiresApproval)
    XCTAssertEqual(state.detail, LoginItemMessage.requiresApproval)
    XCTAssertTrue(state.detail?.contains("登录项") == true)

    for raw in [0, 1, 3] {
      XCTAssertNil(LoginItemStateMapper.state(forRawValue: raw).detail)
    }
  }

  // MARK: - Error mapping

  func testOnlyAlreadyRegisteredAndJobNotFoundAreIdempotent() {
    for code in [
      LoginItemErrorMapper.alreadyRegistered,
      LoginItemErrorMapper.jobNotFound,
    ] {
      XCTAssertTrue(
        LoginItemErrorMapper.isIdempotent(error(code)),
        "error \(code) must be treated as idempotent"
      )
    }
    for code in [
      LoginItemErrorMapper.invalidSignature,
      LoginItemErrorMapper.launchDeniedByUser,
      0,
      42,
    ] {
      XCTAssertFalse(
        LoginItemErrorMapper.isIdempotent(error(code)),
        "error \(code) must not be treated as idempotent"
      )
    }
  }

  func testInvalidSignatureMapsToReadableError() {
    let state = LoginItemErrorMapper.state(
      for: error(LoginItemErrorMapper.invalidSignature)
    )
    XCTAssertEqual(state.status, .error)
    XCTAssertEqual(state.detail, LoginItemMessage.invalidSignature)
    XCTAssertTrue(state.detail?.contains("ad-hoc") == true)
    XCTAssertTrue(state.detail?.contains("手动添加") == true)
  }

  func testLaunchDeniedByUserMapsToRequiresApproval() {
    let state = LoginItemErrorMapper.state(
      for: error(LoginItemErrorMapper.launchDeniedByUser)
    )
    XCTAssertEqual(state.status, .requiresApproval)
    XCTAssertEqual(state.detail, LoginItemMessage.requiresApproval)
  }

  func testUnknownErrorDetailIncludesDomainAndCode() {
    let state = LoginItemErrorMapper.state(
      for: NSError(
        domain: "CustomDomain",
        code: 77,
        userInfo: [NSLocalizedDescriptionKey: "boom"]
      )
    )
    XCTAssertEqual(state.status, .error)
    let detail = state.detail ?? ""
    XCTAssertTrue(detail.contains("boom"))
    XCTAssertTrue(detail.contains("CustomDomain"))
    XCTAssertTrue(detail.contains("77"))
  }

  /// The numeric codes come from ServiceManagement and only mean something
  /// inside that error domain. An unrelated framework that happens to use the
  /// same number must fall through to the generic error instead of being
  /// reported as an ad-hoc signature or a user denial.
  func testForeignErrorDomainsAreNotMappedByServiceManagementCode() {
    let wrongSignature = NSError(
      domain: "CustomDomain",
      code: LoginItemErrorMapper.invalidSignature,
      userInfo: [NSLocalizedDescriptionKey: "foreign signature error"]
    )
    let signatureState = LoginItemErrorMapper.state(for: wrongSignature)
    XCTAssertEqual(signatureState.status, .error)
    XCTAssertNotEqual(
      signatureState.detail,
      LoginItemMessage.invalidSignature,
      "another domain's code 3 is not a ServiceManagement signature error"
    )
    XCTAssertTrue(signatureState.detail?.contains("CustomDomain") == true)

    let foreignDenial = NSError(
      domain: "CustomDomain",
      code: LoginItemErrorMapper.launchDeniedByUser
    )
    let denialState = LoginItemErrorMapper.state(for: foreignDenial)
    XCTAssertEqual(denialState.status, .error)
    XCTAssertNotEqual(denialState.status, .requiresApproval)
    XCTAssertNotEqual(denialState.detail, LoginItemMessage.requiresApproval)
  }

  /// Idempotency is the same kind of code table: code 12/6 from a foreign
  /// domain must not make the caller report "already done".
  func testIdempotentCodesFromForeignDomainsAreNotIdempotent() {
    for code in [
      LoginItemErrorMapper.alreadyRegistered,
      LoginItemErrorMapper.jobNotFound,
    ] {
      XCTAssertFalse(
        LoginItemErrorMapper.isIdempotent(
          NSError(domain: "CustomDomain", code: code)
        ),
        "foreign-domain code \(code) must not be treated as idempotent"
      )
    }
  }

  func testUnsupportedOperationErrorKeepsItsReason() {
    let operationError = LoginItemOperationError.unsupported("不在应用程序文件夹")
    let state = LoginItemErrorMapper.state(for: operationError)
    XCTAssertEqual(state.status, .unsupported)
    XCTAssertEqual(state.detail, "不在应用程序文件夹")
    XCTAssertFalse(LoginItemErrorMapper.isIdempotent(operationError))
  }

  func testAvailabilityMessagesStayActionable() {
    XCTAssertTrue(LoginItemMessage.notInApplications.contains("应用程序"))
    XCTAssertTrue(LoginItemMessage.invalidSignature.contains("ad-hoc"))
    XCTAssertTrue(LoginItemMessage.invalidSignature.contains("手动添加"))
    XCTAssertTrue(LoginItemMessage.requiresApproval.contains("登录项"))
    XCTAssertFalse(LoginItemMessage.notInApplications.contains("macOS 13"))
    XCTAssertFalse(LoginItemMessage.invalidSignature.contains("macOS 13"))
  }

  func testApplicationsFolderCheckComparesTheParentDirectory() {
    XCTAssertTrue(
      SystemLoginItemService.isInsideApplicationsFolder(
        URL(fileURLWithPath: "/Applications/Anker.app")
      )
    )
    XCTAssertFalse(
      SystemLoginItemService.isInsideApplicationsFolder(
        URL(fileURLWithPath: "/Applications-old/Anker.app")
      )
    )
    XCTAssertFalse(
      SystemLoginItemService.isInsideApplicationsFolder(
        URL(fileURLWithPath: "/Applications/Nested/Anker.app")
      )
    )
    XCTAssertFalse(
      SystemLoginItemService.isInsideApplicationsFolder(
        URL(fileURLWithPath: "/Anker.app")
      )
    )

    let realHome = SystemLoginItemService.realUserHomeDirectory()
    XCTAssertFalse(
      realHome.path.contains("/Library/Containers/"),
      "realUserHomeDirectory must resolve outside the App Sandbox container: \(realHome.path)"
    )
    XCTAssertTrue(
      SystemLoginItemService.isInsideApplicationsFolder(
        realHome.appendingPathComponent("Applications/Anker.app")
      )
    )
    XCTAssertFalse(
      SystemLoginItemService.isInsideApplicationsFolder(
        realHome.appendingPathComponent("Applications-backup/Anker.app")
      )
    )

    // Under App Sandbox, FileManager.default.homeDirectoryForCurrentUser points
    // inside ~/Library/Containers/<bundle-id>/Data; ~/Applications must match
    // the real user home rather than the sandbox container.
    let sandboxContainerHome = realHome.appendingPathComponent(
      "Library/Containers/io.github.lionelsy.d3200bridge/Data",
      isDirectory: true
    )
    XCTAssertFalse(
      SystemLoginItemService.isInsideApplicationsFolder(
        sandboxContainerHome.appendingPathComponent("Applications/D3200 Bridge.app")
      ),
      "a container-scoped Applications path must not pass as ~/Applications"
    )
    XCTAssertTrue(
      SystemLoginItemService.isInsideApplicationsFolder(
        URL(fileURLWithPath: "/private/tmp/custom-home/Applications/D3200 Bridge.app"),
        userHome: URL(fileURLWithPath: "/private/tmp/custom-home", isDirectory: true)
      )
    )
  }

  // MARK: - Channel contract

  func testChannelConstantsMatchTheDartContract() {
    XCTAssertEqual(LoginItemChannel.channelName, "soundcore/loginItem")
    XCTAssertEqual(LoginItemChannel.statusMethod, "status")
    XCTAssertEqual(LoginItemChannel.setEnabledMethod, "setEnabled")
    XCTAssertEqual(LoginItemChannel.openSettingsMethod, "openSettings")
  }

  func testStatusMethodOnlyReadsTheSystemState() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(status: .enabled, detail: nil)
    let harness = LoginItemHarness(service)

    XCTAssertEqual(
      harness.messenger.installedChannels,
      [LoginItemChannel.channelName]
    )
    let payload = statePayload(harness.invoke(LoginItemChannel.statusMethod))
    XCTAssertEqual(payload?["status"] as? String, "enabled")
    XCTAssertNil(payload?["detail"])

    XCTAssertEqual(service.currentStateCalls, 1)
    XCTAssertEqual(service.registerCalls, 0)
    XCTAssertEqual(service.unregisterCalls, 0)
  }

  func testStatusMethodReportsRequiresApprovalWithDetail() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(
      status: .requiresApproval,
      detail: LoginItemMessage.requiresApproval
    )
    let payload = statePayload(
      LoginItemHarness(service).invoke(LoginItemChannel.statusMethod)
    )
    XCTAssertEqual(payload?["status"] as? String, "requiresApproval")
    XCTAssertEqual(
      payload?["detail"] as? String,
      LoginItemMessage.requiresApproval
    )
    XCTAssertEqual(service.registerCalls + service.unregisterCalls, 0)
  }

  func testRegisterSuccessReReadsSystemStateInsteadOfReportingIntent() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(status: .notRegistered, detail: nil)
    service.registerResultState = LoginItemState(status: .enabled, detail: nil)
    let harness = LoginItemHarness(service)

    let payload = statePayload(
      harness.invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "enabled")
    XCTAssertEqual(service.registerCalls, 1)
    XCTAssertEqual(service.unregisterCalls, 0)
    // The result came from the post-register status read, not from a
    // hard-coded success state.
    XCTAssertEqual(service.currentStateCalls, 1)
  }

  func testUnregisterSuccessReReadsSystemState() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(status: .enabled, detail: nil)
    service.unregisterResultState = LoginItemState(status: .notRegistered, detail: nil)
    let harness = LoginItemHarness(service)

    let payload = statePayload(
      harness.invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": false]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "notRegistered")
    XCTAssertEqual(service.unregisterCalls, 1)
    XCTAssertEqual(service.registerCalls, 0)
    XCTAssertEqual(service.currentStateCalls, 1)
  }

  func testAlreadyRegisteredIsIdempotentAndFallsBackToStatus() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(status: .enabled, detail: nil)
    service.registerError = error(LoginItemErrorMapper.alreadyRegistered)
    let harness = LoginItemHarness(service)

    let payload = statePayload(
      harness.invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "enabled")
    XCTAssertEqual(service.registerCalls, 1)
    XCTAssertEqual(service.currentStateCalls, 1)
  }

  func testJobNotFoundOnDisableIsIdempotentAndFallsBackToStatus() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(status: .notRegistered, detail: nil)
    service.unregisterError = error(LoginItemErrorMapper.jobNotFound)
    let harness = LoginItemHarness(service)

    let payload = statePayload(
      harness.invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": false]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "notRegistered")
    XCTAssertEqual(service.unregisterCalls, 1)
    XCTAssertEqual(service.currentStateCalls, 1)
  }

  func testRegisterInvalidSignatureDoesNotCrashAndReturnsReadableError() {
    let service = FakeLoginItemService()
    service.registerError = error(LoginItemErrorMapper.invalidSignature)
    let harness = LoginItemHarness(service)

    let payload = statePayload(
      harness.invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "error")
    XCTAssertEqual(
      payload?["detail"] as? String,
      LoginItemMessage.invalidSignature
    )
    XCTAssertEqual(service.currentStateCalls, 0)

    // The channel survives the failure and still answers a read-only status
    // query, so a failed toggle cannot wedge the settings page.
    let statusAfterFailure = statePayload(
      harness.invoke(LoginItemChannel.statusMethod)
    )
    XCTAssertEqual(statusAfterFailure?["status"] as? String, "notRegistered")
  }

  func testRegisterLaunchDeniedMapsToRequiresApproval() {
    let service = FakeLoginItemService()
    service.registerError = error(LoginItemErrorMapper.launchDeniedByUser)
    let payload = statePayload(
      LoginItemHarness(service).invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "requiresApproval")
    XCTAssertEqual(
      payload?["detail"] as? String,
      LoginItemMessage.requiresApproval
    )
  }

  func testUnregisterGenericFailureReturnsReadableError() {
    let service = FakeLoginItemService()
    service.unregisterError = NSError(
      domain: "CustomDomain",
      code: 77,
      userInfo: [NSLocalizedDescriptionKey: "boom"]
    )
    let payload = statePayload(
      LoginItemHarness(service).invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": false]
      )
    )
    XCTAssertEqual(payload?["status"] as? String, "error")
    let detail = payload?["detail"] as? String ?? ""
    XCTAssertTrue(detail.contains("boom"))
    XCTAssertTrue(detail.contains("CustomDomain"))
    XCTAssertTrue(detail.contains("77"))
  }

  func testUnsupportedAvailabilityNeverCallsRegisterOrUnregister() {
    let service = FakeLoginItemService()
    let unsupportedDetail = "自定义不支持原因"
    service.availability = .unsupported(unsupportedDetail)
    let harness = LoginItemHarness(service)

    for enabled in [true, false] {
      let payload = statePayload(
        harness.invoke(
          LoginItemChannel.setEnabledMethod,
          ["enabled": enabled]
        )
      )
      XCTAssertEqual(payload?["status"] as? String, "unsupported")
      XCTAssertEqual(payload?["detail"] as? String, unsupportedDetail)
    }
    XCTAssertEqual(service.registerCalls, 0)
    XCTAssertEqual(service.unregisterCalls, 0)
    XCTAssertEqual(service.currentStateCalls, 0)
  }

  func testMalformedSetEnabledArgumentsReturnAChannelError() {
    let service = FakeLoginItemService()
    let harness = LoginItemHarness(service)
    let malformedArguments: [Any?] = [
      nil,
      "yes",
      ["enabled": "true"],
      ["on": true],
      [:] as [String: Any],
    ]

    for arguments in malformedArguments {
      let error = flutterError(
        harness.invoke(
          LoginItemChannel.setEnabledMethod,
          arguments
        )
      )
      XCTAssertEqual(error?.code, "bad_args")
    }
    XCTAssertEqual(service.registerCalls, 0)
    XCTAssertEqual(service.unregisterCalls, 0)
  }

  func testOpenSettingsDelegatesToTheService() {
    let service = FakeLoginItemService()
    service.openSettingsResult = true
    let harness = LoginItemHarness(service)

    guard case .value(let value) = harness.invoke(
      LoginItemChannel.openSettingsMethod
    ) else {
      return XCTFail("openSettings should return a boolean result")
    }
    XCTAssertEqual(value as? Bool, true)
    XCTAssertEqual(service.openSettingsCalls, 1)
  }

  // MARK: - System settings deep link

  /// Opening the login-items pane is a help action, not a state change. It
  /// must stay available when the app cannot register itself (outside
  /// /Applications, not registered yet, or waiting for approval), otherwise
  /// the user is told to fix it manually with no way to get there. The
  /// injected opener keeps the test from launching System Settings.
  func testOpenSystemSettingsRunsWhenRegistrationIsUnavailable() {
    var opens = 0
    let service = SystemLoginItemService(openSettingsHandler: {
      opens += 1
      return true
    })

    XCTAssertTrue(service.openSystemSettings())
    XCTAssertEqual(opens, 1)
  }

  /// The boolean reply is the deep link's own result, not a hard-coded true.
  func testOpenSystemSettingsPropagatesAFailedOpen() {
    let service = SystemLoginItemService(openSettingsHandler: { false })
    XCTAssertFalse(service.openSystemSettings())
  }

  func testUnknownMethodIsNotImplemented() {
    let harness = LoginItemHarness(FakeLoginItemService())
    guard case .notImplemented = harness.invoke("unknown") else {
      return XCTFail("unknown methods must reply with FlutterMethodNotImplemented")
    }
  }

  // MARK: - Reason codes and system error text

  func testReasonRawValuesMatchTheDartContract() {
    XCTAssertEqual(
      LoginItemReason.requiresApproval.rawValue,
      "requiresApproval"
    )
    XCTAssertEqual(
      LoginItemReason.notInApplications.rawValue,
      "notInApplications"
    )
    XCTAssertEqual(
      LoginItemReason.invalidSignature.rawValue,
      "invalidSignature"
    )
    XCTAssertEqual(LoginItemReason.operationFailed.rawValue, "operationFailed")
    XCTAssertEqual(LoginItemReason.unavailable.rawValue, "unavailable")
    XCTAssertNil(
      LoginItemReason(rawValue: "macos12"),
      "the macOS 12 reason code is gone on the macOS 14 baseline"
    )
  }

  func testStateMapperAttachesReasonOnlyForRequiresApproval() {
    let approval = LoginItemStateMapper.state(forRawValue: 2)
    XCTAssertEqual(approval.status, .requiresApproval)
    XCTAssertEqual(approval.reason, .requiresApproval)
    XCTAssertNil(approval.errorText)
    let approvalPayload = approval.dictionary
    XCTAssertEqual(approvalPayload["reason"] as? String, "requiresApproval")
    XCTAssertNil(approvalPayload["errorText"])
    XCTAssertEqual(approvalPayload.count, 3)

    for raw in [0, 1, 3, 4, -1, Int.max] {
      let state = LoginItemStateMapper.state(forRawValue: raw)
      XCTAssertNil(state.reason, "raw \(raw) must not carry a reason")
      XCTAssertNil(state.errorText, "raw \(raw) must not carry an error text")
      XCTAssertNil(state.dictionary["reason"], "raw \(raw) payload")
      XCTAssertNil(state.dictionary["errorText"], "raw \(raw) payload")
    }
  }

  func testErrorMapperAttachesReasonCodes() {
    let invalid = LoginItemErrorMapper.state(
      for: error(LoginItemErrorMapper.invalidSignature)
    )
    XCTAssertEqual(invalid.status, .error)
    XCTAssertEqual(invalid.reason, .invalidSignature)
    XCTAssertNil(invalid.errorText)
    XCTAssertEqual(invalid.dictionary["reason"] as? String, "invalidSignature")
    XCTAssertNil(invalid.dictionary["errorText"])
    XCTAssertEqual(invalid.dictionary.count, 3)

    let denied = LoginItemErrorMapper.state(
      for: error(LoginItemErrorMapper.launchDeniedByUser)
    )
    XCTAssertEqual(denied.status, .requiresApproval)
    XCTAssertEqual(denied.reason, .requiresApproval)
    XCTAssertNil(denied.errorText)
    XCTAssertEqual(denied.dictionary["reason"] as? String, "requiresApproval")
    XCTAssertNil(denied.dictionary["errorText"])
    XCTAssertEqual(denied.dictionary.count, 3)

    // A foreign domain's code 3 is not a signature failure; it is the generic
    // operation failure and keeps the system error text.
    let foreignSignature = LoginItemErrorMapper.state(
      for: NSError(
        domain: "CustomDomain",
        code: LoginItemErrorMapper.invalidSignature,
        userInfo: [NSLocalizedDescriptionKey: "foreign signature error"]
      )
    )
    XCTAssertEqual(foreignSignature.status, .error)
    XCTAssertEqual(foreignSignature.reason, .operationFailed)
    XCTAssertTrue(
      foreignSignature.errorText?.contains("foreign signature error") == true
    )
    XCTAssertEqual(foreignSignature.errorCode, "CustomDomain 3")
  }

  func testOperationFailedCarriesTheSystemErrorText() {
    let state = LoginItemErrorMapper.state(
      for: NSError(
        domain: "CustomDomain",
        code: 77,
        userInfo: [NSLocalizedDescriptionKey: "boom"]
      )
    )
    XCTAssertEqual(state.status, .error)
    XCTAssertEqual(state.reason, .operationFailed)
    let expectedErrorText = "boom"
    let expectedErrorCode = "CustomDomain 77"
    XCTAssertEqual(state.errorText, expectedErrorText)
    XCTAssertEqual(state.errorCode, expectedErrorCode)
    XCTAssertEqual(state.detail, "登录项操作失败：boom（CustomDomain 77）")

    let payload = state.dictionary
    XCTAssertEqual(payload["reason"] as? String, "operationFailed")
    XCTAssertEqual(payload["errorText"] as? String, expectedErrorText)
    XCTAssertEqual(payload["errorCode"] as? String, expectedErrorCode)
    XCTAssertEqual(payload["detail"] as? String, state.detail)
    XCTAssertEqual(payload.count, 5)

    let serviceState = LoginItemErrorMapper.state(
      for: NSError(
        domain: LoginItemErrorMapper.serviceManagementDomain,
        code: 42
      )
    )
    XCTAssertEqual(serviceState.status, .error)
    XCTAssertEqual(serviceState.reason, .operationFailed)
    let serviceErrorText = serviceState.errorText ?? ""
    let serviceErrorCode = serviceState.errorCode ?? ""
    XCTAssertFalse(serviceErrorText.isEmpty)
    XCTAssertEqual(serviceErrorCode, "SMAppServiceErrorDomain 42")
    XCTAssertEqual(
      serviceState.detail,
      "登录项操作失败：\(serviceErrorText)（\(serviceErrorCode)）"
    )
    XCTAssertEqual(
      serviceState.dictionary["errorText"] as? String,
      serviceErrorText
    )
    XCTAssertEqual(
      serviceState.dictionary["errorCode"] as? String,
      serviceErrorCode
    )
  }

  func testUnsupportedStatesDeriveReasonFromDetail() {
    let cases: [(String, LoginItemReason)] = [
      (LoginItemMessage.notInApplications, .notInApplications),
      ("自定义不支持原因", .unavailable),
      (LoginItemMessage.invalidSignature, .unavailable),
    ]
    for (detail, expected) in cases {
      let state = LoginItemErrorMapper.unsupportedState(detail: detail)
      XCTAssertEqual(state.status, .unsupported)
      XCTAssertEqual(state.detail, detail)
      XCTAssertEqual(state.reason, expected, detail)
      XCTAssertNil(state.errorText, detail)
      XCTAssertEqual(
        state.dictionary["reason"] as? String,
        expected.rawValue,
        detail
      )
      XCTAssertNil(state.dictionary["errorText"], detail)
      XCTAssertEqual(
        LoginItemErrorMapper.unsupportedReason(for: detail),
        expected,
        detail
      )
    }

    let oldMacOS12DetailError = LoginItemErrorMapper.state(
      for: LoginItemOperationError.unsupported("macOS 12 不支持")
    )
    XCTAssertEqual(oldMacOS12DetailError.status, .unsupported)
    XCTAssertEqual(oldMacOS12DetailError.reason, .unavailable)
    XCTAssertEqual(oldMacOS12DetailError.detail, "macOS 12 不支持")

    let notInAppsError = LoginItemErrorMapper.state(
      for: LoginItemOperationError.unsupported(
        LoginItemMessage.notInApplications
      )
    )
    XCTAssertEqual(notInAppsError.reason, .notInApplications)
    XCTAssertEqual(notInAppsError.detail, LoginItemMessage.notInApplications)

    let otherError = LoginItemErrorMapper.state(
      for: LoginItemOperationError.unsupported("不在应用程序文件夹")
    )
    XCTAssertEqual(otherError.reason, .unavailable)
    XCTAssertEqual(otherError.detail, "不在应用程序文件夹")
  }

  func testDictionaryOmitsAbsentReasonAndEmptyErrorText() {
    let bare = LoginItemState(status: .enabled, detail: nil)
    XCTAssertEqual(bare.dictionary.count, 1)
    XCTAssertNil(bare.dictionary["reason"])
    XCTAssertNil(bare.dictionary["errorText"])
    XCTAssertNil(bare.dictionary["errorCode"])
    XCTAssertNil(bare.reason)
    XCTAssertNil(bare.errorText)
    XCTAssertNil(bare.errorCode)

    let empty = LoginItemState(
      status: .error,
      detail: "",
      reason: nil,
      errorText: ""
    )
    XCTAssertEqual(empty.dictionary.count, 1)
    XCTAssertEqual(empty.dictionary["status"] as? String, "error")

    let reasonOnly = LoginItemState(
      status: .error,
      detail: "detail",
      reason: .operationFailed,
      errorText: ""
    )
    XCTAssertEqual(reasonOnly.dictionary.count, 3)
    XCTAssertEqual(reasonOnly.dictionary["reason"] as? String, "operationFailed")
    XCTAssertNil(reasonOnly.dictionary["errorText"])
    XCTAssertNil(reasonOnly.dictionary["errorCode"])
  }

  func testChannelCarriesReasonAndErrorTextWithoutChangingDetail() {
    let service = FakeLoginItemService()
    service.state = LoginItemState(
      status: .requiresApproval,
      detail: LoginItemMessage.requiresApproval,
      reason: .requiresApproval
    )
    let approvalPayload = statePayload(
      LoginItemHarness(service).invoke(LoginItemChannel.statusMethod)
    )
    XCTAssertEqual(approvalPayload?["status"] as? String, "requiresApproval")
    XCTAssertEqual(
      approvalPayload?["detail"] as? String,
      LoginItemMessage.requiresApproval
    )
    XCTAssertEqual(approvalPayload?["reason"] as? String, "requiresApproval")
    XCTAssertNil(approvalPayload?["errorText"])

    service.state = LoginItemErrorMapper.state(
      for: NSError(
        domain: "CustomDomain",
        code: 77,
        userInfo: [NSLocalizedDescriptionKey: "boom"]
      )
    )
    let failurePayload = statePayload(
      LoginItemHarness(service).invoke(LoginItemChannel.statusMethod)
    )
    XCTAssertEqual(failurePayload?["status"] as? String, "error")
    XCTAssertEqual(failurePayload?["reason"] as? String, "operationFailed")
    XCTAssertEqual(failurePayload?["errorText"] as? String, "boom")
    XCTAssertEqual(failurePayload?["errorCode"] as? String, "CustomDomain 77")
    XCTAssertEqual(
      failurePayload?["detail"] as? String,
      "登录项操作失败：boom（CustomDomain 77）"
    )

    let invalidService = FakeLoginItemService()
    invalidService.registerError = error(LoginItemErrorMapper.invalidSignature)
    let invalidPayload = statePayload(
      LoginItemHarness(invalidService).invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(invalidPayload?["status"] as? String, "error")
    XCTAssertEqual(invalidPayload?["reason"] as? String, "invalidSignature")
    XCTAssertEqual(
      invalidPayload?["detail"] as? String,
      LoginItemMessage.invalidSignature
    )
    XCTAssertNil(invalidPayload?["errorText"])

    let deniedService = FakeLoginItemService()
    deniedService.registerError = error(LoginItemErrorMapper.launchDeniedByUser)
    let deniedPayload = statePayload(
      LoginItemHarness(deniedService).invoke(
        LoginItemChannel.setEnabledMethod,
        ["enabled": true]
      )
    )
    XCTAssertEqual(deniedPayload?["status"] as? String, "requiresApproval")
    XCTAssertEqual(deniedPayload?["reason"] as? String, "requiresApproval")
    XCTAssertEqual(
      deniedPayload?["detail"] as? String,
      LoginItemMessage.requiresApproval
    )
  }

  func testChannelUnsupportedReasonFollowsTheAvailabilityDetail() {
    let cases: [(String, String)] = [
      (LoginItemMessage.notInApplications, "notInApplications"),
      ("自定义不支持原因", "unavailable"),
    ]
    for (detail, expectedReason) in cases {
      let service = FakeLoginItemService()
      service.availability = .unsupported(detail)
      let harness = LoginItemHarness(service)
      for enabled in [true, false] {
        let payload = statePayload(
          harness.invoke(
            LoginItemChannel.setEnabledMethod,
            ["enabled": enabled]
          )
        )
        XCTAssertEqual(payload?["status"] as? String, "unsupported")
        XCTAssertEqual(payload?["detail"] as? String, detail)
        XCTAssertEqual(
          payload?["reason"] as? String,
          expectedReason,
          detail
        )
        XCTAssertNil(payload?["errorText"])
      }
      XCTAssertEqual(service.registerCalls, 0)
      XCTAssertEqual(service.unregisterCalls, 0)
    }
  }
}
