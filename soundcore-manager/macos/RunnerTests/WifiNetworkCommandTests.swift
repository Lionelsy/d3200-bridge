import Foundation
import XCTest

@testable import Soundcore_Manager

/// One scripted `networksetup` result for a test.
private func wifiResult(
  _ status: Int32 = 0,
  _ output: String = "",
  launchFailed: Bool = false
) -> WifiCommandResult {
  WifiCommandResult(status: status, output: output, launchFailed: launchFailed)
}

/// Injected command runner: records every argv and answers from a closure.
private final class ScriptedRunner: WifiCommandRunning {
  typealias Handler = ([String], TimeInterval) -> WifiCommandResult

  private let handler: Handler
  private(set) var calls: [[String]] = []

  init(_ handler: @escaping Handler) {
    self.handler = handler
  }

  func run(_ arguments: [String], timeout: TimeInterval) -> WifiCommandResult {
    calls.append(arguments)
    return handler(arguments, timeout)
  }
}

/// Wi-Fi command layer: pure parsing of `networksetup` output, the exact argv
/// handed to the runner, the outcome mapping and the asynchronous channel
/// dispatch.
///
/// No test starts a real association or reads the real Wi-Fi state: every
/// command goes through a scripted runner.
final class WifiNetworkCommandTests: XCTestCase {
  // MARK: - Helpers

  private func wifiRunner(
    list: String = "Hardware Port: Wi-Fi\nDevice: en0\n",
    power: String = "Wi-Fi Power (en0): On\n",
    powerStatus: Int32 = 0,
    network: String = "Current Wi-Fi Network: Work\n",
    setResult: WifiCommandResult = WifiCommandResult(
      status: 0,
      output: "",
      launchFailed: false
    )
  ) -> ScriptedRunner {
    ScriptedRunner { arguments, _ in
      switch arguments.first {
      case "-listallhardwareports":
        return wifiResult(0, list)
      case "-getairportpower":
        return wifiResult(powerStatus, power)
      case "-getairportnetwork":
        return wifiResult(0, network)
      case "-setairportnetwork":
        return setResult
      default:
        return wifiResult(1, "unexpected command")
      }
    }
  }

  private func snapshot(_ outcome: WifiChannelOutcome) -> [String: Any]? {
    guard case let .success(value) = outcome else { return nil }
    return value as? [String: Any]
  }

  private func stringOutcome(_ outcome: WifiChannelOutcome) -> String? {
    guard case let .success(value) = outcome else { return nil }
    return value as? String
  }

  private func boolOutcome(_ outcome: WifiChannelOutcome) -> Bool? {
    guard case let .success(value) = outcome else { return nil }
    return value as? Bool
  }

  // MARK: - WifiCLI parsing

  func testInterfaceDiscoveryPrefersTheWiFiPort() {
    XCTAssertEqual(
      WifiCLI.wifiInterface(
        fromListAllHardwarePorts: "Hardware Port: Wi-Fi\nDevice: en0\n"
      ),
      "en0"
    )
    XCTAssertEqual(
      WifiCLI.wifiInterface(
        fromListAllHardwarePorts:
          "Hardware Port: Ethernet\nDevice: en1\n\n"
          + "Hardware Port: Wi-Fi\nDevice: en0\n"
      ),
      "en0",
      "the Wi-Fi port must win over an earlier Ethernet entry"
    )
    XCTAssertEqual(
      WifiCLI.wifiInterface(
        fromListAllHardwarePorts: "Hardware Port: AirPort\nDevice: en1\n"
      ),
      "en1",
      "older systems still call the port AirPort"
    )
    XCTAssertNil(
      WifiCLI.wifiInterface(
        fromListAllHardwarePorts: "Hardware Port: Ethernet\nDevice: en1\n"
      )
    )
    XCTAssertNil(WifiCLI.wifiInterface(fromListAllHardwarePorts: ""))
  }

  func testPowerStateParsing() {
    XCTAssertTrue(
      WifiCLI.isPoweredOn(fromGetAirportPower: "Wi-Fi Power (en0): On\n")
    )
    XCTAssertTrue(
      WifiCLI.isPoweredOn(fromGetAirportPower: "AirPort Power (en1): On\n")
    )
    XCTAssertFalse(
      WifiCLI.isPoweredOn(fromGetAirportPower: "Wi-Fi Power (en0): Off\n")
    )
    XCTAssertFalse(WifiCLI.isPoweredOn(fromGetAirportPower: ""))
    XCTAssertFalse(WifiCLI.isPoweredOn(fromGetAirportPower: "unexpected"))
  }

  func testSsidStateParsing() {
    let known = WifiCLI.ssidState(
      fromGetAirportNetwork: "Current Wi-Fi Network: Work\n",
      status: 0
    )
    XCTAssertEqual(known.state, .known)
    XCTAssertEqual(known.ssid, "Work")

    let legacy = WifiCLI.ssidState(
      fromGetAirportNetwork: "Current Airport Network: Home Net\n",
      status: 0
    )
    XCTAssertEqual(legacy.state, .known)
    XCTAssertEqual(legacy.ssid, "Home Net")

    let notAssociated = WifiCLI.ssidState(
      fromGetAirportNetwork: "You are not associated with an AirPort network.\n",
      status: 0
    )
    XCTAssertEqual(notAssociated.state, .notAssociated)
    XCTAssertNil(notAssociated.ssid)

    let redacted = WifiCLI.ssidState(
      fromGetAirportNetwork: "<redacted>\n",
      status: 0
    )
    XCTAssertEqual(redacted.state, .unknown)
    XCTAssertNil(redacted.ssid)

    let upperRedacted = WifiCLI.ssidState(
      fromGetAirportNetwork: "Current Wi-Fi Network: <REDACTED>\n",
      status: 0
    )
    XCTAssertEqual(upperRedacted.state, .unknown)

    let failedStatus = WifiCLI.ssidState(
      fromGetAirportNetwork: "Current Wi-Fi Network: Work\n",
      status: 1
    )
    XCTAssertEqual(
      failedStatus.state,
      .unknown,
      "a failed call cannot prove the association"
    )

    let emptyValue = WifiCLI.ssidState(
      fromGetAirportNetwork: "Current Wi-Fi Network:   \n",
      status: 0
    )
    XCTAssertEqual(emptyValue.state, .unknown)
    XCTAssertNil(emptyValue.ssid)

    let empty = WifiCLI.ssidState(fromGetAirportNetwork: "", status: 0)
    XCTAssertEqual(empty.state, .unknown)
    XCTAssertNotEqual(
      empty.state,
      .notAssociated,
      "empty output is unreadable, not 'not associated'"
    )

    let noise = WifiCLI.ssidState(
      fromGetAirportNetwork: "something else entirely",
      status: 0
    )
    XCTAssertEqual(noise.state, .unknown)
  }

  func testJoinOutcomeMapping() {
    XCTAssertEqual(
      WifiCLI.outcome(status: 0, output: ""),
      .joined,
      "networksetup prints nothing on a successful association"
    )
    XCTAssertEqual(
      WifiCLI.outcome(status: 0, output: "You are now connected to \"Work\".\n"),
      .joined
    )
    XCTAssertEqual(
      WifiCLI.outcome(
        status: 0,
        output:
          "You are now connected to \"Work\".\n"
          + "You are not authorized to change your network settings."
      ),
      .joined,
      "the success phrase is matched before the error phrases"
    )
    XCTAssertEqual(
      WifiCLI.outcome(
        status: 1,
        output: "You are not authorized to change your network settings."
      ),
      .permissionDenied
    )
    XCTAssertEqual(
      WifiCLI.outcome(status: 1, output: "permission denied"),
      .permissionDenied
    )
    XCTAssertEqual(
      WifiCLI.outcome(status: 1, output: "Operation not permitted"),
      .permissionDenied
    )
    XCTAssertEqual(
      WifiCLI.outcome(status: 1, output: "Could not find network Work."),
      .failed
    )
    XCTAssertEqual(
      WifiCLI.outcome(status: 1, output: "Error: something went wrong"),
      .failed
    )
    XCTAssertEqual(WifiCLI.outcome(status: 1, output: "failed"), .failed)
    XCTAssertEqual(
      WifiCLI.outcome(status: 12, output: ""),
      .failed,
      "an unexplained non-zero exit is a failure"
    )
  }

  func testCredentialValidationUsesUtf8Bytes() {
    XCTAssertTrue(WifiCLI.isValidSSID("Work"))
    XCTAssertTrue(WifiCLI.isValidSSID("Café"))
    XCTAssertFalse(WifiCLI.isValidSSID(""))
    XCTAssertTrue(WifiCLI.isValidSSID(String(repeating: "a", count: 32)))
    XCTAssertFalse(WifiCLI.isValidSSID(String(repeating: "a", count: 33)))
    XCTAssertTrue(
      WifiCLI.isValidSSID(String(repeating: "😀", count: 8)),
      "eight four-byte scalars are exactly 32 bytes"
    )
    XCTAssertFalse(WifiCLI.isValidSSID(String(repeating: "😀", count: 9)))
    XCTAssertFalse(WifiCLI.isValidSSID("a\nb"))

    XCTAssertTrue(WifiCLI.isValidPassword(""))
    XCTAssertTrue(WifiCLI.isValidPassword(String(repeating: "p", count: 63)))
    XCTAssertFalse(WifiCLI.isValidPassword(String(repeating: "p", count: 64)))
    XCTAssertFalse(WifiCLI.isValidPassword("p\u{0001}"))
  }

  // MARK: - Parsing the channel request

  func testParseAcceptsTheThreeCommands() {
    if case let .command(command) = WifiNetworkChannel.parse(
      method: "capability",
      arguments: nil
    ) {
      guard case .capability = command else {
        return XCTFail("capability")
      }
    } else {
      XCTFail("capability must parse into a command")
    }

    let join = WifiNetworkChannel.parse(
      method: "joinHidden",
      arguments: ["ssid": "Work", "password": ""]
    )
    if case let .command(command) = join {
      guard case let .joinHidden(ssid, password) = command else {
        return XCTFail("joinHidden")
      }
      XCTAssertEqual(ssid, "Work")
      XCTAssertEqual(password, "")
    } else {
      XCTFail("joinHidden must parse into a command")
    }

    let associate = WifiNetworkChannel.parse(
      method: "associateSaved",
      arguments: ["ssid": "Home"]
    )
    if case let .command(command) = associate {
      guard case let .associateSaved(ssid) = command else {
        return XCTFail("associateSaved")
      }
      XCTAssertEqual(ssid, "Home")
    } else {
      XCTFail("associateSaved must parse into a command")
    }
  }

  func testParseRejectsUnknownMethodsAndBadArguments() {
    if case .notImplemented = WifiNetworkChannel.parse(
      method: "bogus",
      arguments: nil
    ) {
      // Expected.
    } else {
      XCTFail("an unknown method must not parse")
    }

    let badArguments: [(String, Any?)] = [
      ("joinHidden", nil),
      ("joinHidden", ["password": "pw"]),
      ("joinHidden", ["ssid": "", "password": "pw"]),
      ("joinHidden", ["ssid": String(repeating: "a", count: 33), "password": "pw"]),
      ("joinHidden", ["ssid": "a\nb", "password": "pw"]),
      ("joinHidden", ["ssid": "Work", "password": String(repeating: "p", count: 64)]),
      ("joinHidden", ["ssid": "Work", "password": 1]),
      ("associateSaved", nil),
      ("associateSaved", [:]),
    ]
    for (method, arguments) in badArguments {
      if case .badArguments = WifiNetworkChannel.parse(
        method: method,
        arguments: arguments
      ) {
        // Expected.
      } else {
        XCTFail("\(method) must reject \(String(describing: arguments))")
      }
    }
  }

  // MARK: - Capability command

  func testCapabilityReadsTheInterfacePowerAndNetwork() {
    let runner = wifiRunner()

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "known")
    XCTAssertEqual(status?["ssid"] as? String, "Work")
    XCTAssertEqual(runner.calls, [
      ["-listallhardwareports"],
      ["-getairportpower", "en0"],
      ["-getairportnetwork", "en0"],
    ])
  }

  func testCapabilityWithoutAWiFiPortIsUnsupported() {
    let runner = wifiRunner(list: "Hardware Port: Ethernet\nDevice: en1\n")

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["supported"] as? Bool, false)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertNil(status?["ssid"])
  }

  func testCapabilityReportsPoweredOffAsNotAssociated() {
    let runner = wifiRunner(power: "Wi-Fi Power (en0): Off\n")

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(
      status?["ssidState"] as? String,
      "notAssociated",
      "Wi-Fi that is off is not associated with anything"
    )
    XCTAssertNil(status?["ssid"])
  }

  func testCapabilityKeepsARedactedSSIDUnknown() {
    let runner = wifiRunner(network: "<redacted>\n")

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertNil(status?["ssid"], "a redacted SSID is unknown, never echoed")
  }

  func testCapabilityMapsAnAirPortNotAssociatedMessage() {
    let runner = wifiRunner(
      network: "You are not associated with an AirPort network.\n"
    )

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["ssidState"] as? String, "notAssociated")
  }

  func testCapabilityDegradesWhenNetworksetupCannotLaunch() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(0, "", launchFailed: true)
    }

    let status = snapshot(WifiNetworkChannel.execute(.capability, runner: runner))

    XCTAssertEqual(status?["supported"] as? Bool, false)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
  }

  func testCapabilityTreatsAnUnreadablePowerStateAsUnsupported() {
    // "Powered off" is a claim the restore path acts on by clearing its record,
    // so only an explicit `: Off` may produce it. A non-zero exit, empty
    // output, the command runner's timeout shape (status -1 with no output) and
    // anything unrecognized must stay unknown: reporting them as powered off
    // would leave a Mac that is still on the hotspot with no network to restore.
    let unreadable: [(String, ScriptedRunner)] = [
      (
        "non-zero exit",
        wifiRunner(power: "Error: could not read power state\n", powerStatus: 1)
      ),
      ("empty output", wifiRunner(power: "", powerStatus: 0)),
      ("timeout shape", wifiRunner(power: "", powerStatus: -1)),
      (
        "unrecognized text",
        wifiRunner(power: "Wi-Fi Power (en0): Unclear\n", powerStatus: 0)
      ),
    ]

    for (name, runner) in unreadable {
      let status = snapshot(
        WifiNetworkChannel.execute(.capability, runner: runner)
      )
      XCTAssertEqual(status?["supported"] as? Bool, false, name)
      XCTAssertEqual(status?["poweredOn"] as? Bool, false, name)
      XCTAssertEqual(status?["ssidState"] as? String, "unknown", name)
      XCTAssertNil(status?["ssid"], name)
    }
  }

  func testPowerStateParsingIsTriState() {
    XCTAssertEqual(
      WifiCLI.powerState(fromGetAirportPower: "Wi-Fi Power (en0): On\n"),
      true
    )
    XCTAssertEqual(
      WifiCLI.powerState(fromGetAirportPower: "AirPort Power (en1): Off\n"),
      false
    )
    XCTAssertNil(WifiCLI.powerState(fromGetAirportPower: ""))
    XCTAssertNil(WifiCLI.powerState(fromGetAirportPower: "unexpected"))
    XCTAssertNil(
      WifiCLI.powerState(
        fromGetAirportPower: "Wi-Fi Power (en0): Unclear\n"
      )
    )
    XCTAssertTrue(
      WifiCLI.isPoweredOn(fromGetAirportPower: "Wi-Fi Power (en0): On\n"),
      "the admission check keeps its existing false-on-unreadable semantics"
    )
    XCTAssertFalse(WifiCLI.isPoweredOn(fromGetAirportPower: ""))
  }

  // MARK: - joinHidden command

  func testJoinHiddenPassesThePasswordOnlyWhenPresent() {
    let runner = wifiRunner(
      setResult: wifiResult(0, "You are now connected to \"Work\".\n")
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "s3cret"),
      runner: runner
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(
      runner.calls.last,
      ["-setairportnetwork", "en0", "Work", "s3cret"]
    )
    for call in runner.calls.dropLast() {
      XCTAssertFalse(call.contains("s3cret"), "the password leaks into \(call)")
    }
    XCTAssertFalse(
      (stringOutcome(outcome) ?? "").contains("s3cret"),
      "the reply must never echo the password"
    )
  }

  func testJoinHiddenOmitsAnEmptyPassword() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: ""),
      runner: runner
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work"])
  }

  func testJoinHiddenRefusesWhenTheAdapterIsNotCapable() {
    let poweredOff = wifiRunner(
      power: "Wi-Fi Power (en0): Off\n",
      setResult: wifiResult(0, "")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: poweredOff
        )
      ),
      "notCapable"
    )
    XCTAssertFalse(
      poweredOff.calls.contains { $0.first == "-setairportnetwork" },
      "a powered-off adapter must not try to associate"
    )

    let noPort = wifiRunner(
      list: "Hardware Port: Ethernet\nDevice: en1\n",
      setResult: wifiResult(0, "")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: noPort
        )
      ),
      "notCapable"
    )

    let cannotLaunch = ScriptedRunner { _, _ in
      wifiResult(0, "", launchFailed: true)
    }
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: cannotLaunch
        )
      ),
      "notCapable"
    )
  }

  func testJoinHiddenMapsPermissionAndFailureOutputs() {
    let denied = wifiRunner(
      setResult: wifiResult(
        1,
        "You are not authorized to change your network settings."
      )
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: denied
        )
      ),
      "permissionDenied"
    )

    let failed = wifiRunner(
      setResult: wifiResult(1, "Could not find network Work.")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: failed
        )
      ),
      "failed"
    )

    let cannotLaunch = wifiRunner(
      setResult: wifiResult(0, "", launchFailed: true)
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: cannotLaunch
        )
      ),
      "failed"
    )
  }

  // MARK: - associateSaved command

  func testAssociateSavedOnlyReportsSuccessForACleanZeroExit() {
    let ok = wifiRunner(setResult: wifiResult(0, ""))
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(.associateSaved(ssid: "Home"), runner: ok)
      ),
      true
    )
    XCTAssertEqual(ok.calls.last, ["-setairportnetwork", "en0", "Home"])

    let notFound = wifiRunner(
      setResult: wifiResult(0, "Could not find network Home.")
    )
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(
          .associateSaved(ssid: "Home"),
          runner: notFound
        )
      ),
      false
    )

    let error = wifiRunner(setResult: wifiResult(1, "Error: association failed"))
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(.associateSaved(ssid: "Home"), runner: error)
      ),
      false
    )

    let cannotLaunch = ScriptedRunner { _, _ in
      wifiResult(0, "", launchFailed: true)
    }
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(
          .associateSaved(ssid: "Home"),
          runner: cannotLaunch
        )
      ),
      false
    )
  }

  // MARK: - Asynchronous dispatch

  func testDispatchRunsTheCommandOffTheCallingThread() {
    let runner = ScriptedRunner { arguments, _ in
      Thread.sleep(forTimeInterval: 0.2)
      switch arguments.first {
      case "-listallhardwareports":
        return wifiResult(0, "Hardware Port: Wi-Fi\nDevice: en0\n")
      case "-getairportpower":
        return wifiResult(0, "Wi-Fi Power (en0): On\n")
      default:
        return wifiResult(0, "Current Wi-Fi Network: Work\n")
      }
    }
    let channel = WifiNetworkChannel(
      runner: runner,
      workQueue: DispatchQueue(label: "test.wifi.work"),
      callbackQueue: DispatchQueue(label: "test.wifi.callback")
    )
    let lock = NSLock()
    var outcomes: [WifiChannelOutcome] = []
    let done = expectation(description: "completion")

    channel.dispatch(method: "capability", arguments: nil) { outcome in
      lock.lock()
      outcomes.append(outcome)
      lock.unlock()
      done.fulfill()
    }

    XCTAssertTrue(
      outcomes.isEmpty,
      "the command must not run on the calling thread"
    )

    wait(for: [done], timeout: 10)
    Thread.sleep(forTimeInterval: 0.1)

    lock.lock()
    let count = outcomes.count
    let first = outcomes.first
    lock.unlock()

    XCTAssertEqual(count, 1, "completion is called exactly once")
    guard let outcome = first else {
      return XCTFail("dispatch never completed")
    }
    let status = snapshot(outcome)
    XCTAssertEqual(status?["ssid"] as? String, "Work")
  }

  func testInvalidRequestsCompleteSynchronously() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let channel = WifiNetworkChannel(
      runner: runner,
      workQueue: DispatchQueue(label: "test.wifi.work"),
      callbackQueue: DispatchQueue(label: "test.wifi.callback")
    )
    var outcomes: [WifiChannelOutcome] = []

    channel.dispatch(method: "bogus", arguments: nil) { outcomes.append($0) }
    XCTAssertEqual(
      outcomes.count,
      1,
      "an unknown method must complete before dispatch returns"
    )
    if case .notImplemented = outcomes[0] {
      // Expected.
    } else {
      XCTFail("an unknown method must report not implemented")
    }

    channel.dispatch(method: "joinHidden", arguments: ["ssid": ""]) {
      outcomes.append($0)
    }
    XCTAssertEqual(outcomes.count, 2)
    if case .badArguments = outcomes[1] {
      // Expected.
    } else {
      XCTFail("bad arguments must be rejected")
    }

    XCTAssertTrue(runner.calls.isEmpty, "invalid requests never reach the runner")
  }
}
