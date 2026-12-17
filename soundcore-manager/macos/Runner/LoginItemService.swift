import Cocoa
import FlutterMacOS
import ServiceManagement

/// The five states the settings switch understands. Raw values are the string
/// contract consumed by `lib/platform/login_item_service.dart`.
enum LoginItemStatus: String, Equatable {
  case enabled
  case requiresApproval
  case notRegistered
  case unsupported
  case error
}

/// One immutable system answer plus an optional actionable explanation.
struct LoginItemState: Equatable {
  let status: LoginItemStatus
  let detail: String?

  var isEnabled: Bool {
    status == .enabled || status == .requiresApproval
  }

  /// Wire shape: `{status: String, detail?: String}`. A nil detail is omitted
  /// rather than sent as `null`.
  var dictionary: [String: Any] {
    var payload: [String: Any] = ["status": status.rawValue]
    if let detail, !detail.isEmpty {
      payload["detail"] = detail
    }
    return payload
  }
}

enum LoginItemMessage {
  static let requiresApproval =
    "已注册，等待系统允许。请在「系统设置 → 通用 → 登录项」中允许本 App。"
  static let macos12 =
    "当前 macOS 版本不支持自动设置登录项（需 macOS 13 或更新版本）。"
    + "请在「系统偏好设置 → 用户与群组 → 登录项」中手动添加本 App。"
  static let notInApplications =
    "请先把 App 移到「应用程序」文件夹，再开启登录时自动启动。"
  static let invalidSignature =
    "当前构建为 ad-hoc 签名，系统拒绝注册登录项。"
    + "请在「系统设置 → 通用 → 登录项」中手动添加本 App。"
}

/// Maps `SMAppService.Status` into the five-state UI model.
///
/// The input is the raw `Int` value (0 notRegistered, 1 enabled,
/// 2 requiresApproval, 3 notFound). Keeping it as `Int` makes the whole table
/// testable on a macOS 12 deployment target without naming the macOS 13-only
/// `SMAppService.Status` type outside the adapter.
enum LoginItemStateMapper {
  static func status(forRawValue raw: Int) -> LoginItemStatus {
    switch raw {
    case 0, 3:
      // notRegistered and notFound: both are retryable. Mapping notFound to
      // unsupported would leave the switch permanently disabled.
      return .notRegistered
    case 1:
      return .enabled
    case 2:
      return .requiresApproval
    default:
      return .error
    }
  }

  static func state(forRawValue raw: Int) -> LoginItemState {
    let status = status(forRawValue: raw)
    return LoginItemState(status: status, detail: detail(for: status))
  }

  static func detail(for status: LoginItemStatus) -> String? {
    status == .requiresApproval ? LoginItemMessage.requiresApproval : nil
  }
}

/// Error codes from `SMErrors.h`. They are stable and available on macOS 12,
/// unlike the `SMAppServiceErrorDomain` constant (macOS 15+), so the domain is
/// compared as a string and the codes are mapped only inside it.
enum LoginItemErrorMapper {
  static let invalidSignature = 3
  static let jobNotFound = 6
  static let launchDeniedByUser = 11
  static let alreadyRegistered = 12

  /// The only domain whose numeric codes are meaningful here. An unrelated
  /// framework using code 3 or 11 must fall through to the generic error
  /// instead of being reported as a signature failure or a user denial.
  static let serviceManagementDomain = "SMAppServiceErrorDomain"

  /// Already registered / nothing to remove: the request is idempotent and
  /// the caller must re-read status instead of reporting a failure.
  static func isIdempotent(_ error: Error) -> Bool {
    let nsError = error as NSError
    guard nsError.domain == serviceManagementDomain else { return false }
    return nsError.code == alreadyRegistered || nsError.code == jobNotFound
  }

  static func state(for error: Error) -> LoginItemState {
    if let operationError = error as? LoginItemOperationError,
       case .unsupported(let reason) = operationError {
      return LoginItemState(status: .unsupported, detail: reason)
    }
    let nsError = error as NSError
    guard nsError.domain == serviceManagementDomain else {
      return genericState(for: nsError)
    }
    switch nsError.code {
    case invalidSignature:
      return LoginItemState(
        status: .error,
        detail: LoginItemMessage.invalidSignature
      )
    case launchDeniedByUser:
      return LoginItemState(
        status: .requiresApproval,
        detail: LoginItemMessage.requiresApproval
      )
    default:
      return genericState(for: nsError)
    }
  }

  private static func genericState(for nsError: NSError) -> LoginItemState {
    LoginItemState(
      status: .error,
      detail: "登录项操作失败：\(nsError.localizedDescription)"
        + "（\(nsError.domain) \(nsError.code)）"
    )
  }
}

enum LoginItemAvailability: Equatable {
  case available
  case unsupported(String)
}

/// Test seam. RunnerTests inject a fake and assert the channel only *reads*
/// status on mount; register/unregister are never exercised against the real
/// system.
protocol LoginItemServicing {
  var availability: LoginItemAvailability { get }

  /// Read-only. Must never register or unregister.
  func currentState() -> LoginItemState

  func register() throws
  func unregister() throws
  func openSystemSettings() -> Bool
}

enum LoginItemOperationError: LocalizedError {
  case unsupported(String)

  var errorDescription: String? {
    switch self {
    case .unsupported(let reason):
      return reason
    }
  }
}

/// The only place in the Runner that names `SMAppService`.
///
/// Every reference sits inside `#available(macOS 13.0, *)`, so a macOS 12
/// launch never loads the macOS 13-only class. The app bundle must also live
/// in /Applications or ~/Applications: a Debug build under `build/` would
/// register a path that is later deleted (and an ad-hoc signature may be
/// rejected outright), so it reports an honest unsupported state instead.
final class SystemLoginItemService: LoginItemServicing {
  /// Injected deep-link opener. `nil` (production) asks ServiceManagement;
  /// RunnerTests inject it so opening the pane can be observed without
  /// launching System Settings.
  private let openSettingsHandler: (() -> Bool)?

  init(openSettingsHandler: (() -> Bool)? = nil) {
    self.openSettingsHandler = openSettingsHandler
  }

  var availability: LoginItemAvailability {
    guard #available(macOS 13.0, *) else {
      return .unsupported(LoginItemMessage.macos12)
    }
    guard Self.isInsideApplicationsFolder(Bundle.main.bundleURL) else {
      return .unsupported(LoginItemMessage.notInApplications)
    }
    return .available
  }

  func currentState() -> LoginItemState {
    switch availability {
    case .unsupported(let reason):
      return LoginItemState(status: .unsupported, detail: reason)
    case .available:
      guard #available(macOS 13.0, *) else {
        return LoginItemState(
          status: .unsupported,
          detail: LoginItemMessage.macos12
        )
      }
      return LoginItemStateMapper.state(
        forRawValue: SMAppService.mainApp.status.rawValue
      )
    }
  }

  func register() throws {
    if case .unsupported(let reason) = availability {
      throw LoginItemOperationError.unsupported(reason)
    }
    guard #available(macOS 13.0, *) else {
      throw LoginItemOperationError.unsupported(LoginItemMessage.macos12)
    }
    try Self.refuseRealRegistrationUnderTests()
    try SMAppService.mainApp.register()
  }

  func unregister() throws {
    if case .unsupported(let reason) = availability {
      throw LoginItemOperationError.unsupported(reason)
    }
    guard #available(macOS 13.0, *) else {
      throw LoginItemOperationError.unsupported(LoginItemMessage.macos12)
    }
    try Self.refuseRealRegistrationUnderTests()
    try SMAppService.mainApp.unregister()
  }

  /// Opening the login-items pane is a help action, not a state change: it
  /// stays available while the app cannot register itself (outside
  /// /Applications, not registered yet, or waiting for approval), otherwise
  /// the user is told to fix it manually with no way to get there.
  func openSystemSettings() -> Bool {
    if let openSettingsHandler {
      return openSettingsHandler()
    }
    guard #available(macOS 13.0, *) else { return false }
    SMAppService.openSystemSettingsLoginItems()
    return true
  }

  /// Debug-only guard for the app-hosted test target. A stray test must never
  /// write the developer's real login items; protocol fakes never reach here.
  private static func refuseRealRegistrationUnderTests() throws {
#if DEBUG
    let underXCTest = NSClassFromString("XCTestCase") != nil
      || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    if underXCTest {
      NSLog("%@", "[LoginItem] refusing real register/unregister under XCTest")
      throw LoginItemOperationError.unsupported(
        "测试环境禁止修改系统登录项。请在真机 App 中操作。"
      )
    }
#endif
  }

  /// Compares the *parent directory* of the bundle, not a path prefix, so
  /// `/Applications-old/Foo.app` cannot pass.
  static func isInsideApplicationsFolder(_ bundleURL: URL) -> Bool {
    let parent = bundleURL.standardizedFileURL
      .deletingLastPathComponent()
      .path
    if parent == "/Applications" { return true }
    let userApplications = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Applications", isDirectory: true)
      .standardizedFileURL
      .path
    return parent == userApplications
  }
}

/// `soundcore/loginItem` channel. Contract (see
/// `lib/platform/login_item_service.dart`):
/// - `status` → `{status, detail?}` (read-only)
/// - `setEnabled {enabled}` → `{status, detail?}` (never throws)
/// - `openSettings` → bool
final class LoginItemChannel {
  static let channelName = "soundcore/loginItem"
  static let statusMethod = "status"
  static let setEnabledMethod = "setEnabled"
  static let openSettingsMethod = "openSettings"

  private let service: LoginItemServicing
  /// Retains the Flutter channel; the messenger only keeps the handler.
  private var channel: FlutterMethodChannel?

  init(service: LoginItemServicing = SystemLoginItemService()) {
    self.service = service
  }

  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    channel = methodChannel
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case Self.statusMethod:
      // Mounting Settings or refreshing on activation is read-only. This is
      // the boundary that keeps RunnerTests (app-hosted) from registering a
      // real login item.
      result(service.currentState().dictionary)
    case Self.setEnabledMethod:
      guard
        let arguments = call.arguments as? [String: Any],
        let enabled = arguments["enabled"] as? Bool
      else {
        result(FlutterError(
          code: "bad_args",
          message: "setEnabled requires {enabled: bool}",
          details: nil
        ))
        return
      }
      result(setEnabled(enabled).dictionary)
    case Self.openSettingsMethod:
      result(service.openSystemSettings())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Runs the explicit user request. The returned state is a hint for the
  /// error/approval copy only: Dart always re-reads `status` afterwards, so a
  /// failed register can never be displayed as success.
  private func setEnabled(_ enabled: Bool) -> LoginItemState {
    if case .unsupported(let reason) = service.availability {
      // Never call register/unregister on macOS 12, outside /Applications, or
      // in a build without the adapter. Report the reason instead of reusing
      // an unrelated cached status.
      return LoginItemState(status: .unsupported, detail: reason)
    }

    do {
      if enabled {
        try service.register()
      } else {
        try service.unregister()
      }
    } catch {
      if !LoginItemErrorMapper.isIdempotent(error) {
        NSLog("%@", "[LoginItem] setEnabled(\(enabled)) failed: \(error)")
        return LoginItemErrorMapper.state(for: error)
      }
      // alreadyRegistered / jobNotFound: fall through to the system status.
    }
    return service.currentState()
  }
}
