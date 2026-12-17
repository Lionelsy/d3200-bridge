import FlutterMacOS
import Foundation

/// What the current association read can prove.
enum WifiSsidState: String {
  case known
  case notAssociated
  case unknown
}

/// Outcome of one `networksetup -setairportnetwork` attempt, as the channel
/// reports it to Dart.
enum WifiJoinOutcome: String {
  case joined
  case notCapable
  case permissionDenied
  case failed
}

/// One capability read, shaped as the channel dictionary.
struct WifiNetworkSnapshot {
  let supported: Bool
  let poweredOn: Bool
  let ssidState: WifiSsidState
  let ssid: String?

  /// The wire payload: `ssid` is only present when the association is proven.
  var dictionary: [String: Any] {
    var payload: [String: Any] = [
      "supported": supported,
      "poweredOn": poweredOn,
      "ssidState": ssidState.rawValue,
    ]
    if ssidState == .known, let ssid, !ssid.isEmpty {
      payload["ssid"] = ssid
    }
    return payload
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
    if lowered.contains("could not find") ||
      lowered.contains("failed") ||
      lowered.contains("error") {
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
        let killDeadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < killDeadline {
          Thread.sleep(forTimeInterval: 0.05)
        }
      }
      if !process.isRunning {
        process.waitUntilExit()
      }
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
/// The method call only parses; every `networksetup` invocation runs on a
/// private serial queue so the Flutter main thread never waits on a process.
/// The channel instance is retained because the messenger only keeps the
/// handler.
final class WifiNetworkChannel {
  static let channelName = "soundcore/wifi"

  /// Read-only commands must fit one second-scale budget.
  static let queryTimeout: TimeInterval = 5

  /// An association may need longer; the platform gives it twenty seconds.
  static let mutationTimeout: TimeInterval = 20

  private var channel: FlutterMethodChannel?
  private let runner: WifiCommandRunning
  private let workQueue: DispatchQueue
  private let callbackQueue: DispatchQueue

  init(
    runner: WifiCommandRunning = WifiCommandRunner(),
    workQueue: DispatchQueue = DispatchQueue(label: "soundcore.wifi"),
    callbackQueue: DispatchQueue = .main
  ) {
    self.runner = runner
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
  /// runner or the real Wi-Fi state.
  static func parse(method: String, arguments: Any?) -> WifiChannelParse {
    switch method {
    case "capability":
      return .command(.capability)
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
  static func execute(
    _ command: WifiChannelCommand,
    runner: WifiCommandRunning
  ) -> WifiChannelOutcome {
    switch command {
    case .capability:
      return .success(capabilitySnapshot(runner: runner).dictionary)
    case let .joinHidden(ssid, password):
      guard let interface = capableInterface(runner: runner) else {
        return .success(WifiJoinOutcome.notCapable.rawValue)
      }
      var arguments = ["-setairportnetwork", interface, ssid]
      if !password.isEmpty {
        arguments.append(password)
      }
      let result = runner.run(arguments, timeout: mutationTimeout)
      if result.launchFailed {
        return .success(WifiJoinOutcome.failed.rawValue)
      }
      return .success(
        WifiCLI.outcome(status: result.status, output: result.output).rawValue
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
        let outcome = Self.execute(command, runner: self.runner)
        self.callbackQueue.async {
          completion(outcome)
        }
      }
    }
  }

  /// The interface when the adapter can associate right now: a Wi-Fi port
  /// exists and is powered on. Any launch failure or unreadable output makes
  /// the adapter non-capable.
  private static func capableInterface(
    runner: WifiCommandRunning
  ) -> String? {
    let list = runner.run(["-listallhardwareports"], timeout: queryTimeout)
    guard
      !list.launchFailed,
      let interface = WifiCLI.wifiInterface(
        fromListAllHardwarePorts: list.output
      )
    else {
      return nil
    }
    let power = runner.run(
      ["-getairportpower", interface],
      timeout: queryTimeout
    )
    guard
      !power.launchFailed,
      WifiCLI.isPoweredOn(fromGetAirportPower: power.output)
    else {
      return nil
    }
    return interface
  }

  private static func capabilitySnapshot(
    runner: WifiCommandRunning
  ) -> WifiNetworkSnapshot {
    let unsupported = WifiNetworkSnapshot(
      supported: false,
      poweredOn: false,
      ssidState: .unknown,
      ssid: nil
    )

    let list = runner.run(["-listallhardwareports"], timeout: queryTimeout)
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
      timeout: queryTimeout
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
        ssidState: .notAssociated,
        ssid: nil
      )
    }
    let network = runner.run(
      ["-getairportnetwork", interface],
      timeout: queryTimeout
    )
    guard !network.launchFailed else { return unsupported }
    let state = WifiCLI.ssidState(
      fromGetAirportNetwork: network.output,
      status: network.status
    )
    return WifiNetworkSnapshot(
      supported: true,
      poweredOn: true,
      ssidState: state.state,
      ssid: state.ssid
    )
  }
}
