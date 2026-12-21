import CoreWLAN
import FlutterMacOS
import Foundation

/// What the current association read can prove.
enum WifiSsidState: String {
  case known
  case unnamed
  case notAssociated
  case unknown
}

/// Outcome of one join attempt, as the channel reports it to Dart.
enum WifiJoinOutcome: String {
  case joined
  case notCapable
  case wifiOff
  case permissionDenied
  case adminRequired
  case notFound
  case failed
}

/// One capability read, shaped as the channel dictionary.
struct WifiNetworkSnapshot {
  let supported: Bool
  let poweredOn: Bool
  let interfaceName: String
  let associated: Bool
  let ssidState: WifiSsidState
  let ssid: String?
  let adminRequiredForAssociation: Bool
  let canDisassociate: Bool
  let backend: String

  /// The wire payload: `ssid` is only present when the association is proven.
  var dictionary: [String: Any] {
    var payload: [String: Any] = [
      "supported": supported,
      "poweredOn": poweredOn,
      "interfaceName": interfaceName,
      "associated": associated,
      "ssidState": ssidState.rawValue,
      "adminRequiredForAssociation": adminRequiredForAssociation,
      "canDisassociate": canDisassociate,
      "backend": backend,
    ]
    if ssidState == .known, let ssid, !ssid.isEmpty {
      payload["ssid"] = ssid
    }
    return payload
  }
}

// MARK: - CoreWLAN seam

/// Opaque handle to one scanned network. Production holds a `CWNetwork`;
/// RunnerTests use a private fake so no test touches CoreWLAN.
protocol WiFiNetworkRef: AnyObject {}

final class CoreWLANNetworkRef: WiFiNetworkRef {
  let network: CWNetwork

  init(_ network: CWNetwork) {
    self.network = network
  }
}

/// Why a CoreWLAN operation failed, already collapsed to the values the Dart
/// side understands.
enum WifiCoreFailure {
  case permissionDenied
  case adminRequired
  case notFound
  case failed
}

enum WifiScanOutcome {
  case networks([WiFiNetworkRef])
  case failure(WifiCoreFailure)
  case timedOut
}

enum WifiAssociateOutcome {
  case success
  case failure(WifiCoreFailure)
  case timedOut
}

/// One CoreWLAN capability read. `backend` is `"corewlan"`, `"networksetup"`
/// or `"none"`; `interfaceName` is nil when no interface exists.
struct WifiCoreSnapshot {
  let supported: Bool
  let poweredOn: Bool
  let interfaceName: String?
  let associated: Bool
  let ssid: String?
  let ssidState: WifiSsidState
  let adminRequiredForAssociation: Bool
  let canDisassociate: Bool
  let backend: String
}

/// Injectable Wi-Fi backend. Production uses `CoreWLANWiFiManager`; every test
/// injects a fake, so RunnerTests never instantiate or call CoreWLAN.
protocol WiFiManaging: AnyObject {
  var powerOn: Bool { get }
  func snapshot() -> WifiCoreSnapshot
  func scan(ssid: String) -> WifiScanOutcome
  func associate(network: WiFiNetworkRef, password: String) -> WifiAssociateOutcome
  func disassociate() -> Bool
}

/// Production CoreWLAN wrapper. All interface access goes through
/// `CWWiFiClient.shared().interface()`; direct `CWInterface` constructors use
/// a system socket the App Sandbox denies.
final class CoreWLANWiFiManager: WiFiManaging {
  /// `kCWOperationNotPermittedErr` (-3930): the calling process may not
  /// perform the operation.
  private static let operationNotPermittedErrorCode = -3930

  private var interface: CWInterface? {
    CWWiFiClient.shared().interface()
  }

  var powerOn: Bool {
    interface?.powerOn() ?? false
  }

  /// A CoreWLAN read failure is not proof that Wi-Fi is off or disconnected:
  /// `powerOn()` and `interfaceMode()` fold errors into `NO` / `.none`. Keep
  /// the adapter supported, but report `unknown` so callers never clear a
  /// session journal or skip a fail-safe `disassociate()` on a transient error.
  static func readFailureSnapshot(
    interfaceName: String?,
    adminRequiredForAssociation: Bool
  ) -> WifiCoreSnapshot {
    WifiCoreSnapshot(
      supported: true,
      poweredOn: false,
      interfaceName: interfaceName,
      associated: false,
      ssid: nil,
      ssidState: .unknown,
      adminRequiredForAssociation: adminRequiredForAssociation,
      canDisassociate: true,
      backend: "corewlan"
    )
  }

  func snapshot() -> WifiCoreSnapshot {
    guard let interface else {
      return WifiCoreSnapshot(
        supported: false,
        poweredOn: false,
        interfaceName: nil,
        associated: false,
        ssid: nil,
        ssidState: .unknown,
        adminRequiredForAssociation: false,
        canDisassociate: false,
        backend: "none"
      )
    }
    let adminRequired =
      interface.configuration()?.requireAdministratorForAssociation ?? false
    guard let interfaceName = interface.interfaceName,
          let hardwareAddress = interface.hardwareAddress(),
          !hardwareAddress.isEmpty
    else {
      return Self.readFailureSnapshot(
        interfaceName: interface.interfaceName,
        adminRequiredForAssociation: adminRequired
      )
    }
    let poweredOn = interface.powerOn()
    if !poweredOn {
      return WifiCoreSnapshot(
        supported: true,
        poweredOn: false,
        interfaceName: interfaceName,
        associated: false,
        ssid: nil,
        ssidState: .notAssociated,
        adminRequiredForAssociation: adminRequired,
        canDisassociate: true,
        backend: "corewlan"
      )
    }
    let associated = interface.interfaceMode() != .none
    if associated {
      let rawSsid = interface.ssid()
      if let rawSsid, !rawSsid.isEmpty {
        return WifiCoreSnapshot(
          supported: true,
          poweredOn: true,
          interfaceName: interfaceName,
          associated: true,
          ssid: rawSsid,
          ssidState: .known,
          adminRequiredForAssociation: adminRequired,
          canDisassociate: true,
          backend: "corewlan"
        )
      }
      return WifiCoreSnapshot(
        supported: true,
        poweredOn: true,
        interfaceName: interfaceName,
        associated: true,
        ssid: nil,
        ssidState: .unnamed,
        adminRequiredForAssociation: adminRequired,
        canDisassociate: true,
        backend: "corewlan"
      )
    }
    return WifiCoreSnapshot(
      supported: true,
      poweredOn: true,
      interfaceName: interfaceName,
      associated: false,
      ssid: nil,
      ssidState: .notAssociated,
      adminRequiredForAssociation: adminRequired,
      canDisassociate: true,
      backend: "corewlan"
    )
  }

  func scan(ssid: String) -> WifiScanOutcome {
    guard let interface else { return .failure(.failed) }
    do {
      let result = try interface.scanForNetworks(
        withSSID: Data(ssid.utf8),
        includeHidden: true
      )
      let refs: [WiFiNetworkRef] = result.map { network in
        CoreWLANNetworkRef(network) as WiFiNetworkRef
      }
      return .networks(refs)
    } catch {
      return .failure(Self.mapError(error))
    }
  }

  func associate(
    network: WiFiNetworkRef,
    password: String
  ) -> WifiAssociateOutcome {
    guard let interface, let ref = network as? CoreWLANNetworkRef else {
      return .failure(.failed)
    }
    do {
      try interface.associate(to: ref.network, password: password)
      return .success
    } catch {
      return .failure(Self.mapError(error))
    }
  }

  func disassociate() -> Bool {
    guard let interface else { return false }
    interface.disassociate()
    return true
  }

  private static func mapError(_ error: Error) -> WifiCoreFailure {
    let nsError = error as NSError
    if nsError.domain == CWErrorDomain,
       nsError.code == operationNotPermittedErrorCode {
      return .permissionDenied
    }
    return .failed
  }
}

/// No-op backend injected by the app-hosted RunnerTests. Every call fails
/// closed without touching CoreWLAN or spawning a real `networksetup`.
final class DisabledWiFiManager: WiFiManaging {
  var powerOn: Bool { false }

  func snapshot() -> WifiCoreSnapshot {
    WifiCoreSnapshot(
      supported: false,
      poweredOn: false,
      interfaceName: nil,
      associated: false,
      ssid: nil,
      ssidState: .unknown,
      adminRequiredForAssociation: false,
      canDisassociate: false,
      backend: "none"
    )
  }

  func scan(ssid: String) -> WifiScanOutcome { .failure(.failed) }

  func associate(
    network: WiFiNetworkRef,
    password: String
  ) -> WifiAssociateOutcome { .failure(.failed) }

  func disassociate() -> Bool { false }
}

/// No-op command runner paired with `DisabledWiFiManager` under XCTest. It
/// reports a spawn failure so the CLI fallback cannot launch a real process.
final class DisabledWifiCommandRunner: WifiCommandRunning {
  func run(_ arguments: [String], timeout: TimeInterval) -> WifiCommandResult {
    WifiCommandResult(status: -1, output: "", launchFailed: true)
  }
}

/// Pure parsing of `networksetup` output and the credential bounds.
///
/// Nothing here reads the real Wi-Fi state; the runner owns the process. The
/// parsers are deliberately conservative: unreadable output is `unknown`, never
/// `notAssociated`, because treating "cannot tell" as "not on any network"
/// would allow an automatic join with no network to restore.
enum WifiCLI {
  static let networksetup = "/usr/sbin/networksetup"

  /// The Wi-Fi device from `-listallhardwareports`, or `nil` when the machine
  /// has no Wi-Fi port. The Wi-Fi/AirPort block wins over any earlier entry.
  static func wifiInterface(fromListAllHardwarePorts output: String) -> String? {
    var sawWiFiPort = false
    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("Hardware Port:") {
        let name = String(line.dropFirst("Hardware Port:".count))
          .trimmingCharacters(in: .whitespaces)
        sawWiFiPort = (name == "Wi-Fi" || name == "AirPort")
        continue
      }
      guard sawWiFiPort, line.hasPrefix("Device:") else { continue }
      let device = String(line.dropFirst("Device:".count))
        .trimmingCharacters(in: .whitespaces)
      if !device.isEmpty { return device }
    }
    return nil
  }

  /// `Wi-Fi Power (en0): On` / `AirPort Power (en1): On`.
  static func isPoweredOn(fromGetAirportPower output: String) -> Bool {
    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      guard line.contains("Power (") else { continue }
      return line.hasSuffix(": On")
    }
    return false
  }

  /// The power state when the output proves it, `nil` when it does not.
  ///
  /// `isPoweredOn` collapses "off" and "unreadable" to `false`, which is safe
  /// for an admission check but not for a capability snapshot: reporting an
  /// unreadable state as "powered off, not associated" would let a restore
  /// treat a live hotspot association as gone. Only an explicit `: On` / `: Off`
  /// line proves the state; empty output, an error line or a localized string
  /// stays unreadable.
  static func powerState(fromGetAirportPower output: String) -> Bool? {
    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      guard line.contains("Power (") else { continue }
      if line.hasSuffix(": On") { return true }
      if line.hasSuffix(": Off") { return false }
      return nil
    }
    return nil
  }

  /// The current association from `-getairportnetwork`.
  ///
  /// A non-zero exit, an empty value, `<redacted>` (any case) or any unknown
  /// line is `unknown`. Only the explicit "not associated" message may claim
  /// `notAssociated`.
  static func ssidState(
    fromGetAirportNetwork output: String,
    status: Int32
  ) -> (state: WifiSsidState, ssid: String?) {
    guard status == 0 else { return (.unknown, nil) }
    let lowered = output.lowercased()
    if lowered.contains("<redacted>") { return (.unknown, nil) }
    if lowered.contains("not associated") { return (.notAssociated, nil) }
    for prefix in ["Current Wi-Fi Network:", "Current Airport Network:"] {
      guard let range = output.range(of: prefix, options: [.caseInsensitive])
      else { continue }
      let value = String(output[range.upperBound...])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return value.isEmpty ? (.unknown, nil) : (.known, value)
    }
    return (.unknown, nil)
  }

  /// Maps one `-setairportnetwork` result.
  ///
  /// The success phrase is matched before the error phrases: a command that
  /// prints both has associated. `networksetup` prints nothing on success, so
  /// a clean zero exit is also a join.
  static func outcome(status: Int32, output: String) -> WifiJoinOutcome {
    let lowered = output.lowercased()
    if lowered.contains("you are now connected") {
      return .joined
    }
    if lowered.contains("not authorized") ||
      lowered.contains("permission denied") ||
      lowered.contains("operation not permitted") {
      return .permissionDenied
    }
    if lowered.contains("requires administrator") ||
      lowered.contains("administrator") {
      return .adminRequired
    }
    if lowered.contains("could not find") {
      return .notFound
    }
    if lowered.contains("failed") || lowered.contains("error") {
      return .failed
    }
    return status == 0 ? .joined : .failed
  }

  /// 1...32 UTF-8 bytes, no control characters. The byte bound is what the
  /// adapter accepts; a character count is meaningless for non-ASCII names.
  static func isValidSSID(_ ssid: String) -> Bool {
    let bytes = ssid.utf8.count
    guard bytes >= 1, bytes <= 32 else { return false }
    return !containsControlCharacter(ssid)
  }

  /// 0...63 UTF-8 bytes (empty means an open hotspot), no control characters.
  static func isValidPassword(_ password: String) -> Bool {
    password.utf8.count <= 63 && !containsControlCharacter(password)
  }

  private static func containsControlCharacter(_ value: String) -> Bool {
    value.unicodeScalars.contains { scalar in
      scalar.value < 0x20 || scalar.value == 0x7F
    }
  }
}

/// One finished `networksetup` invocation.
struct WifiCommandResult {
  let status: Int32
  let output: String
  let launchFailed: Bool

  init(status: Int32, output: String, launchFailed: Bool) {
    self.status = status
    self.output = output
    self.launchFailed = launchFailed
  }
}

/// The process seam. Non-throwing by design: a sandbox that refuses to spawn
/// `networksetup` reports `launchFailed`, never an error the caller has to
/// catch.
protocol WifiCommandRunning {
  func run(_ arguments: [String], timeout: TimeInterval) -> WifiCommandResult
}

/// Runs `/usr/sbin/networksetup` with an argv array and no shell.
///
/// A command that outlives its budget is terminated and reported as
/// `status = -1`. Neither the arguments nor the output are ever logged here:
/// the arguments can carry an SSID and a password.
struct WifiCommandRunner: WifiCommandRunning {
  func run(_ arguments: [String], timeout: TimeInterval) -> WifiCommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: WifiCLI.networksetup)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe

    do {
      try process.run()
    } catch {
      // A sandbox without process-spawn rights lands here.
      return WifiCommandResult(status: -1, output: "", launchFailed: true)
    }
    // Close the parent's write descriptor so the reader sees EOF when the
    // child exits; otherwise a spawned grandchild could keep the pipe open.
    pipe.fileHandleForWriting.closeFile()

    // Drain the pipe on a background queue so a full buffer cannot block the
    // process while the wait loop polls its state.
    let collected = NSMutableData()
    let lock = NSLock()
    let readerDone = DispatchGroup()
    readerDone.enter()
    DispatchQueue.global(qos: .utility).async {
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      lock.lock()
      collected.append(data)
      lock.unlock()
      readerDone.leave()
    }

    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
      process.terminate()
      // `terminate()` only sends SIGTERM. A child that ignores it must not
      // block the private serial work queue forever, so the wait is bounded
      // and escalates to SIGKILL before returning the timeout result.
      let graceDeadline = Date().addingTimeInterval(0.5)
      while process.isRunning && Date() < graceDeadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
      if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
      }
      // SIGKILL cannot be ignored: reap the child so a timed-out command can
      // never leave a zombie or keep its pid alive after this call returns.
      process.waitUntilExit()
      _ = readerDone.wait(timeout: .now() + 1)
      return WifiCommandResult(status: -1, output: "", launchFailed: false)
    }
    process.waitUntilExit()
    _ = readerDone.wait(timeout: .now() + 1)

    lock.lock()
    let data = collected as Data
    lock.unlock()
    let output = String(data: data, encoding: .utf8) ?? ""
    return WifiCommandResult(
      status: process.terminationStatus,
      output: output,
      launchFailed: false
    )
  }
}

/// One parsed channel request.
enum WifiChannelCommand {
  case capability
  case disassociate
  case joinHidden(ssid: String, password: String)
  case associateSaved(ssid: String)
}

/// Result of parsing a channel call, on the calling thread.
enum WifiChannelParse {
  case command(WifiChannelCommand)
  case badArguments
  case notImplemented
}

/// Result of executing a command, delivered on the callback queue.
enum WifiChannelOutcome {
  case success(Any?)
  case badArguments
  case notImplemented
}

/// `soundcore/wifi` channel.
///
/// The method call only parses; every CoreWLAN call and `networksetup`
/// invocation runs on a private serial queue so the Flutter main thread never
/// waits on blocking Wi-Fi work or a process. The channel instance is retained
/// because the messenger only keeps the handler.
final class WifiNetworkChannel {
  static let channelName = "soundcore/wifi"

  /// Read-only commands must fit one second-scale budget.
  static let queryTimeout: TimeInterval = 5

  /// An association may need longer; the platform gives it twenty seconds.
  static let mutationTimeout: TimeInterval = 20

  /// Total wall-clock deadline for one `joinHidden` request, including the
  /// snapshot, targeted scan, CoreWLAN association and any `networksetup`
  /// fallback. Kept equal to the backstop CLI mutation budget and below the
  /// Dart join / auto-join wait so a late success never outlives the caller.
  static let defaultJoinTimeout: TimeInterval = 20

  /// CoreWLAN targeted scan budget.
  static let defaultScanTimeout: TimeInterval = 4

  /// CoreWLAN association budget.
  static let defaultAssociateTimeout: TimeInterval = 12

  private var channel: FlutterMethodChannel?
  private let runner: WifiCommandRunning
  private let wifi: WiFiManaging
  private let queryTimeoutValue: TimeInterval
  private let joinTimeout: TimeInterval
  private let scanTimeout: TimeInterval
  private let associateTimeout: TimeInterval
  private let workQueue: DispatchQueue
  private let callbackQueue: DispatchQueue

  init(
    runner: WifiCommandRunning = WifiCommandRunner(),
    wifi: WiFiManaging,
    queryTimeout: TimeInterval = WifiNetworkChannel.queryTimeout,
    joinTimeout: TimeInterval = WifiNetworkChannel.defaultJoinTimeout,
    scanTimeout: TimeInterval = WifiNetworkChannel.defaultScanTimeout,
    associateTimeout: TimeInterval = WifiNetworkChannel.defaultAssociateTimeout,
    workQueue: DispatchQueue = DispatchQueue(label: "soundcore.wifi"),
    callbackQueue: DispatchQueue = .main
  ) {
    self.runner = runner
    self.wifi = wifi
    self.queryTimeoutValue = queryTimeout
    self.joinTimeout = joinTimeout
    self.scanTimeout = scanTimeout
    self.associateTimeout = associateTimeout
    self.workQueue = workQueue
    self.callbackQueue = callbackQueue
  }

  /// Installs the handler and keeps the channel alive.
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
      self.dispatch(method: call.method, arguments: call.arguments) { outcome in
        switch outcome {
        case let .success(value):
          result(value)
        case .notImplemented:
          result(FlutterMethodNotImplemented)
        case .badArguments:
          result(
            FlutterError(
              code: "bad_args",
              message: "invalid arguments",
              details: nil
            )
          )
        }
      }
    }
    channel = methodChannel
  }

  /// Pure request parsing. Runs on the calling thread and never touches the
  /// runner, the Wi-Fi backend or the real Wi-Fi state.
  static func parse(method: String, arguments: Any?) -> WifiChannelParse {
    switch method {
    case "capability":
      return .command(.capability)
    case "disassociate":
      if let arguments {
        guard
          let dictionary = arguments as? [String: Any],
          dictionary.isEmpty
        else {
          return .badArguments
        }
      }
      return .command(.disassociate)
    case "joinHidden":
      guard
        let dictionary = arguments as? [String: Any],
        let ssid = dictionary["ssid"] as? String,
        let password = dictionary["password"] as? String,
        WifiCLI.isValidSSID(ssid),
        WifiCLI.isValidPassword(password)
      else {
        return .badArguments
      }
      return .command(.joinHidden(ssid: ssid, password: password))
    case "associateSaved":
      guard
        let dictionary = arguments as? [String: Any],
        let ssid = dictionary["ssid"] as? String,
        WifiCLI.isValidSSID(ssid)
      else {
        return .badArguments
      }
      return .command(.associateSaved(ssid: ssid))
    default:
      return .notImplemented
    }
  }

  /// Runs one command. Never throws; failures become the conservative enum
  /// value or a non-capable snapshot.
  ///
  /// `wifi` has no default so a caller can never accidentally fall through to
  /// CoreWLAN; production passes `CoreWLANWiFiManager()` explicitly and every
  /// test passes a fake.
  static func execute(
    _ command: WifiChannelCommand,
    runner: WifiCommandRunning,
    wifi: WiFiManaging,
    queryTimeout: TimeInterval = WifiNetworkChannel.queryTimeout,
    joinTimeout: TimeInterval = WifiNetworkChannel.defaultJoinTimeout,
    scanTimeout: TimeInterval = WifiNetworkChannel.defaultScanTimeout,
    associateTimeout: TimeInterval = WifiNetworkChannel.defaultAssociateTimeout
  ) -> WifiChannelOutcome {
    switch command {
    case .capability:
      let core = runWithTimeout(
        timeout: queryTimeout,
        timedOut: nil as WifiCoreSnapshot?
      ) {
        wifi.snapshot()
      }
      guard let core else {
        // A hung CoreWLAN read must not block the serial work queue or fall
        // through to a second blocking backend. Report unsupported/unknown.
        return .success(unsupportedSnapshot().dictionary)
      }
      let snapshot = core.supported
        ? wireSnapshot(from: core)
        : cliCapabilitySnapshot(runner: runner, timeout: queryTimeout)
      return .success(snapshot.dictionary)
    case .disassociate:
      let called = runWithTimeout(
        timeout: queryTimeout,
        timedOut: nil as Bool?
      ) {
        wifi.disassociate()
      }
      guard let called else {
        // Disassociate hung: fail closed and keep retrying later.
        return .success(["ok": false, "stillAssociated": true])
      }
      let fresh = runWithTimeout(
        timeout: queryTimeout,
        timedOut: nil as WifiCoreSnapshot?
      ) {
        wifi.snapshot()
      }
      guard let fresh else {
        return .success(["ok": called, "stillAssociated": true])
      }
      if fresh.supported {
        let stillAssociated =
          fresh.ssidState == .unknown || fresh.associated
        return .success([
          "ok": called,
          "stillAssociated": stillAssociated,
        ])
      }
      let cli = cliCapabilitySnapshot(runner: runner, timeout: queryTimeout)
      let stillAssociated =
        cli.supported && cli.ssidState != .notAssociated
      return .success([
        "ok": false,
        "stillAssociated": stillAssociated,
      ])
    case let .joinHidden(ssid, password):
      let deadline = Date().addingTimeInterval(max(joinTimeout, 0))
      guard let snapshotBudget = boundedTimeout(
        queryTimeout,
        deadline: deadline
      ) else {
        return .success(WifiJoinOutcome.failed.rawValue)
      }
      let maybeSnapshot = runWithTimeout(
        timeout: snapshotBudget,
        timedOut: nil as WifiCoreSnapshot?
      ) {
        wifi.snapshot()
      }
      guard let snapshot = maybeSnapshot else {
        return .success(WifiJoinOutcome.failed.rawValue)
      }
      if snapshot.supported {
        if snapshot.ssidState == .unknown {
          // A read failure is not proof that Wi-Fi is off; never turn it into
          // a deterministic wifiOff admission answer.
          return .success(WifiJoinOutcome.failed.rawValue)
        }
        guard snapshot.poweredOn else {
          return .success(WifiJoinOutcome.wifiOff.rawValue)
        }
        if snapshot.adminRequiredForAssociation {
          return .success(WifiJoinOutcome.adminRequired.rawValue)
        }
        guard let scanBudget = boundedTimeout(
          scanTimeout,
          deadline: deadline
        ) else {
          return .success(WifiJoinOutcome.failed.rawValue)
        }
        let scan = runWithTimeout(
          timeout: scanBudget,
          timedOut: WifiScanOutcome.timedOut
        ) {
          wifi.scan(ssid: ssid)
        }
        if case let .networks(networks) = scan, let network = networks.first {
          guard let associateBudget = boundedTimeout(
            associateTimeout,
            deadline: deadline
          ) else {
            return .success(WifiJoinOutcome.failed.rawValue)
          }
          let associated = runWithTimeout(
            timeout: associateBudget,
            timedOut: WifiAssociateOutcome.timedOut
          ) {
            wifi.associate(network: network, password: password)
          }
          switch associated {
          case .success:
            return .success(WifiJoinOutcome.joined.rawValue)
          case .failure(.adminRequired):
            return .success(WifiJoinOutcome.adminRequired.rawValue)
          case .timedOut:
            // The abandoned CoreWLAN association may still land. Starting a
            // concurrent `networksetup` join here could race it and run two
            // associations at once, so a timed-out associate is final.
            return .success(WifiJoinOutcome.failed.rawValue)
          case .failure:
            break
          }
        }
        guard boundedTimeout(mutationTimeout, deadline: deadline) != nil
        else {
          return .success(WifiJoinOutcome.failed.rawValue)
        }
        return .success(
          fallbackCLIJoin(
            snapshot: snapshot,
            ssid: ssid,
            password: password,
            runner: runner,
            deadline: deadline,
            queryTimeout: queryTimeout
          ).rawValue
        )
      }
      return .success(
        joinViaCLI(
          ssid: ssid,
          password: password,
          runner: runner,
          deadline: deadline,
          queryTimeout: queryTimeout
        ).rawValue
      )
    case let .associateSaved(ssid):
      let list = runner.run(["-listallhardwareports"], timeout: queryTimeout)
      guard
        !list.launchFailed,
        let interface = WifiCLI.wifiInterface(
          fromListAllHardwarePorts: list.output
        )
      else {
        return .success(false)
      }
      let result = runner.run(
        ["-setairportnetwork", interface, ssid],
        timeout: mutationTimeout
      )
      guard !result.launchFailed else { return .success(false) }
      // Only a clean zero exit counts: the restore path must not claim a
      // switch-back the command did not prove.
      let joined = WifiCLI.outcome(status: result.status, output: result.output)
      return .success(joined == .joined)
    }
  }

  /// Remaining budget for one blocking step inside a join deadline, or nil
  /// when the overall join budget is exhausted.
  private static func boundedTimeout(
    _ cap: TimeInterval,
    deadline: Date
  ) -> TimeInterval? {
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0 else { return nil }
    return min(max(cap, 0), remaining)
  }

  private static func unsupportedSnapshot() -> WifiNetworkSnapshot {
    WifiNetworkSnapshot(
      supported: false,
      poweredOn: false,
      interfaceName: "",
      associated: false,
      ssidState: .unknown,
      ssid: nil,
      adminRequiredForAssociation: false,
      canDisassociate: false,
      backend: "none"
    )
  }

  /// Parses synchronously; an executable command continues on the work queue
  /// and completes exactly once on the callback queue. An invalid request
  /// completes before `dispatch` returns.
  func dispatch(
    method: String,
    arguments: Any?,
    completion: @escaping (WifiChannelOutcome) -> Void
  ) {
    switch Self.parse(method: method, arguments: arguments) {
    case .notImplemented:
      completion(.notImplemented)
    case .badArguments:
      completion(.badArguments)
    case let .command(command):
      workQueue.async {
        let outcome = Self.execute(
          command,
          runner: self.runner,
          wifi: self.wifi,
          queryTimeout: self.queryTimeoutValue,
          joinTimeout: self.joinTimeout,
          scanTimeout: self.scanTimeout,
          associateTimeout: self.associateTimeout
        )
        self.callbackQueue.async {
          completion(outcome)
        }
      }
    }
  }

  /// Converts a supported CoreWLAN snapshot into the wire shape. Only a
  /// proven, non-empty name survives on `known`; every other state drops it.
  private static func wireSnapshot(
    from core: WifiCoreSnapshot
  ) -> WifiNetworkSnapshot {
    WifiNetworkSnapshot(
      supported: true,
      poweredOn: core.poweredOn,
      interfaceName: core.interfaceName ?? "",
      associated: core.associated,
      ssidState: core.ssidState,
      ssid: core.ssidState == .known ? core.ssid : nil,
      adminRequiredForAssociation: core.adminRequiredForAssociation,
      canDisassociate: core.canDisassociate,
      backend: core.backend
    )
  }

  /// The `networksetup` capability snapshot used when CoreWLAN has no
  /// interface. Conservative parsing is unchanged: unreadable power or
  /// association output stays unsupported/unknown, never powered off.
  private static func cliCapabilitySnapshot(
    runner: WifiCommandRunning,
    timeout: TimeInterval = WifiNetworkChannel.queryTimeout
  ) -> WifiNetworkSnapshot {
    let unsupported = WifiNetworkSnapshot(
      supported: false,
      poweredOn: false,
      interfaceName: "",
      associated: false,
      ssidState: .unknown,
      ssid: nil,
      adminRequiredForAssociation: false,
      canDisassociate: false,
      backend: "none"
    )

    let list = runner.run(["-listallhardwareports"], timeout: timeout)
    guard
      !list.launchFailed,
      let interface = WifiCLI.wifiInterface(
        fromListAllHardwarePorts: list.output
      )
    else {
      return unsupported
    }
    let power = runner.run(
      ["-getairportpower", interface],
      timeout: timeout
    )
    // An unreadable power state (non-zero exit, empty output, timeout shape,
    // unexpected text) must not be reported as "powered off": the restore path
    // clears its record on that answer, and a live hotspot association would
    // then have no network left to switch back to. Report the adapter as
    // unsupported instead, which the service maps to "SSID unknown, keep the
    // record for a retry".
    guard
      !power.launchFailed,
      power.status == 0,
      let poweredOn = WifiCLI.powerState(fromGetAirportPower: power.output)
    else {
      return unsupported
    }
    guard poweredOn else {
      return WifiNetworkSnapshot(
        supported: true,
        poweredOn: false,
        interfaceName: interface,
        associated: false,
        ssidState: .notAssociated,
        ssid: nil,
        adminRequiredForAssociation: false,
        canDisassociate: false,
        backend: "networksetup"
      )
    }
    let network = runner.run(
      ["-getairportnetwork", interface],
      timeout: timeout
    )
    guard !network.launchFailed else { return unsupported }
    let state = WifiCLI.ssidState(
      fromGetAirportNetwork: network.output,
      status: network.status
    )
    return WifiNetworkSnapshot(
      supported: true,
      poweredOn: true,
      interfaceName: interface,
      associated: state.state == .known,
      ssidState: state.state,
      ssid: state.state == .known ? state.ssid : nil,
      adminRequiredForAssociation: false,
      canDisassociate: false,
      backend: "networksetup"
    )
  }

  private static func discoverInterface(
    runner: WifiCommandRunning,
    deadline: Date,
    queryTimeout: TimeInterval
  ) -> String? {
    guard let timeout = boundedTimeout(queryTimeout, deadline: deadline)
    else { return nil }
    let list = runner.run(["-listallhardwareports"], timeout: timeout)
    guard !list.launchFailed else { return nil }
    return WifiCLI.wifiInterface(fromListAllHardwarePorts: list.output)
  }

  /// The `networksetup` join path when CoreWLAN is unavailable: a Wi-Fi port
  /// must exist and be provably powered on. A port that is explicitly off is
  /// `wifiOff`; an absent port or unreadable output is `notCapable`. An
  /// exhausted join deadline is `failed` without running another command.
  private static func joinViaCLI(
    ssid: String,
    password: String,
    runner: WifiCommandRunning,
    deadline: Date,
    queryTimeout: TimeInterval
  ) -> WifiJoinOutcome {
    guard let listTimeout = boundedTimeout(
      queryTimeout,
      deadline: deadline
    ) else { return .failed }
    let list = runner.run(["-listallhardwareports"], timeout: listTimeout)
    guard
      !list.launchFailed,
      let interface = WifiCLI.wifiInterface(
        fromListAllHardwarePorts: list.output
      )
    else {
      return .notCapable
    }
    guard let powerTimeout = boundedTimeout(
      queryTimeout,
      deadline: deadline
    ) else { return .failed }
    let power = runner.run(
      ["-getairportpower", interface],
      timeout: powerTimeout
    )
    guard
      !power.launchFailed,
      power.status == 0,
      let poweredOn = WifiCLI.powerState(fromGetAirportPower: power.output)
    else {
      return .notCapable
    }
    guard poweredOn else { return .wifiOff }
    guard let joinTimeout = boundedTimeout(
      mutationTimeout,
      deadline: deadline
    ) else { return .failed }
    return runCLIJoin(
      interface: interface,
      ssid: ssid,
      password: password,
      runner: runner,
      timeout: joinTimeout
    )
  }

  /// Fallback after a CoreWLAN scan/association failure. The interface comes
  /// from a supported snapshot; if the snapshot had no name, discover it
  /// through `networksetup`. An unavailable interface or port is `notCapable`.
  private static func fallbackCLIJoin(
    snapshot: WifiCoreSnapshot,
    ssid: String,
    password: String,
    runner: WifiCommandRunning,
    deadline: Date,
    queryTimeout: TimeInterval
  ) -> WifiJoinOutcome {
    guard snapshot.poweredOn else { return .wifiOff }
    let interface: String
    if let name = snapshot.interfaceName, !name.isEmpty {
      interface = name
    } else if let discovered = discoverInterface(
      runner: runner,
      deadline: deadline,
      queryTimeout: queryTimeout
    ) {
      interface = discovered
    } else {
      return boundedTimeout(queryTimeout, deadline: deadline) == nil
        ? .failed
        : .notCapable
    }
    guard let timeout = boundedTimeout(mutationTimeout, deadline: deadline)
    else { return .failed }
    return runCLIJoin(
      interface: interface,
      ssid: ssid,
      password: password,
      runner: runner,
      timeout: timeout
    )
  }

  private static func runCLIJoin(
    interface: String,
    ssid: String,
    password: String,
    runner: WifiCommandRunning,
    timeout: TimeInterval
  ) -> WifiJoinOutcome {
    var arguments = ["-setairportnetwork", interface, ssid]
    if !password.isEmpty {
      arguments.append(password)
    }
    let result = runner.run(arguments, timeout: timeout)
    if result.launchFailed {
      return .failed
    }
    return WifiCLI.outcome(status: result.status, output: result.output)
  }
}

/// Box used to hand a blocking result back across the timeout semaphore.
private final class WifiTimeoutBox<T> {
  private let lock = NSLock()
  private var value: T?

  func store(_ value: T) {
    lock.lock()
    self.value = value
    lock.unlock()
  }

  func load() -> T? {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}

/// Runs a blocking CoreWLAN call on a global queue and stops waiting at the
/// budget. A call that finishes after the deadline is ignored: the semaphore
/// wait has already returned the timeout value and the abandoned closure's
/// result is never read.
private func runWithTimeout<T>(
  timeout: TimeInterval,
  timedOut: T,
  _ work: @escaping () -> T
) -> T {
  let semaphore = DispatchSemaphore(value: 0)
  let box = WifiTimeoutBox<T>()
  DispatchQueue.global(qos: .userInitiated).async {
    box.store(work())
    semaphore.signal()
  }
  let milliseconds = max(1, Int(timeout * 1000))
  let waitResult = semaphore.wait(
    timeout: .now() + .milliseconds(milliseconds)
  )
  if waitResult == .timedOut { return timedOut }
  return box.load() ?? timedOut
}
