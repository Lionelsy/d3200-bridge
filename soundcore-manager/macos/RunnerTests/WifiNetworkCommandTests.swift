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

/// One scripted CoreWLAN snapshot. Tests never touch CoreWLAN; the fake
/// manager returns these values instead.
private func coreSnapshot(
  supported: Bool = true,
  poweredOn: Bool = true,
  interfaceName: String? = "en0",
  associated: Bool = true,
  ssid: String? = "Work",
  ssidState: WifiSsidState = .known,
  adminRequiredForAssociation: Bool = false,
  canDisassociate: Bool = true,
  backend: String = "corewlan"
) -> WifiCoreSnapshot {
  WifiCoreSnapshot(
    supported: supported,
    poweredOn: poweredOn,
    interfaceName: interfaceName,
    associated: associated,
    ssid: ssid,
    ssidState: ssidState,
    adminRequiredForAssociation: adminRequiredForAssociation,
    canDisassociate: canDisassociate,
    backend: backend
  )
}

private func unsupportedSnapshot() -> WifiCoreSnapshot {
  coreSnapshot(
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

/// Injected command runner: records every argv and answers from a closure.
private final class ScriptedRunner: WifiCommandRunning {
  typealias Handler = ([String], TimeInterval) -> WifiCommandResult

  private let handler: Handler
  private(set) var calls: [[String]] = []
  private(set) var timeouts: [TimeInterval] = []

  init(_ handler: @escaping Handler) {
    self.handler = handler
  }

  func run(_ arguments: [String], timeout: TimeInterval) -> WifiCommandResult {
    calls.append(arguments)
    timeouts.append(timeout)
    return handler(arguments, timeout)
  }
}

/// Stand-in for a scanned `CWNetwork`; no CoreWLAN object is created.
private final class FakeNetworkRef: WiFiNetworkRef {}

/// Injected Wi-Fi backend: scripted snapshots, scan/associate/disassociate
/// outcomes and call counters. Every value is guarded because timeout tests
/// invoke the blocking calls on a background queue.
private final class FakeWiFiManager: WiFiManaging {
  private let lock = NSLock()
  private var snapshots: [WifiCoreSnapshot]
  private var _powerOn: Bool
  private var _scanOutcome: WifiScanOutcome
  private var _associateOutcome: WifiAssociateOutcome
  private var _disassociateResult: Bool
  private var _scanHandler: ((String) -> WifiScanOutcome)?
  private var _associateHandler: ((WiFiNetworkRef, String) -> WifiAssociateOutcome)?
  private var _snapshotDelay: TimeInterval = 0
  private var _disassociateDelay: TimeInterval = 0
  private var _snapshotCalls = 0
  private var _scanCalls: [String] = []
  private var _associateCalls: [(network: WiFiNetworkRef, password: String)] = []
  private var _disassociateCalls = 0

  convenience init(
    snapshot: WifiCoreSnapshot = coreSnapshot(),
    scanOutcome: WifiScanOutcome = .networks([]),
    associateOutcome: WifiAssociateOutcome = .success,
    disassociateResult: Bool = true
  ) {
    self.init(
      snapshots: [snapshot],
      scanOutcome: scanOutcome,
      associateOutcome: associateOutcome,
      disassociateResult: disassociateResult
    )
  }

  init(
    snapshots: [WifiCoreSnapshot],
    scanOutcome: WifiScanOutcome = .networks([]),
    associateOutcome: WifiAssociateOutcome = .success,
    disassociateResult: Bool = true
  ) {
    self.snapshots = snapshots
    self._powerOn = snapshots.first?.poweredOn ?? false
    self._scanOutcome = scanOutcome
    self._associateOutcome = associateOutcome
    self._disassociateResult = disassociateResult
  }

  private func withLock<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  var powerOn: Bool {
    withLock { _powerOn }
  }

  var scanOutcome: WifiScanOutcome {
    get { withLock { _scanOutcome } }
    set { withLock { _scanOutcome = newValue } }
  }

  var associateOutcome: WifiAssociateOutcome {
    get { withLock { _associateOutcome } }
    set { withLock { _associateOutcome = newValue } }
  }

  var disassociateResult: Bool {
    get { withLock { _disassociateResult } }
    set { withLock { _disassociateResult = newValue } }
  }

  var snapshotDelay: TimeInterval {
    get { withLock { _snapshotDelay } }
    set { withLock { _snapshotDelay = newValue } }
  }

  var disassociateDelay: TimeInterval {
    get { withLock { _disassociateDelay } }
    set { withLock { _disassociateDelay = newValue } }
  }

  var snapshotCalls: Int { withLock { _snapshotCalls } }
  var scanCalls: [String] { withLock { _scanCalls } }
  var associateCalls: [(network: WiFiNetworkRef, password: String)] {
    withLock { _associateCalls }
  }
  var disassociateCalls: Int { withLock { _disassociateCalls } }

  func setScanHandler(_ handler: @escaping (String) -> WifiScanOutcome) {
    withLock { _scanHandler = handler }
  }

  func setAssociateHandler(
    _ handler: @escaping (WiFiNetworkRef, String) -> WifiAssociateOutcome
  ) {
    withLock { _associateHandler = handler }
  }

  func snapshot() -> WifiCoreSnapshot {
    let (delay, next) = withLock { () -> (TimeInterval, WifiCoreSnapshot) in
      _snapshotCalls += 1
      let value: WifiCoreSnapshot
      if snapshots.count > 1 {
        value = snapshots.removeFirst()
      } else if let first = snapshots.first {
        value = first
      } else {
        value = unsupportedSnapshot()
      }
      return (_snapshotDelay, value)
    }
    if delay > 0 {
      Thread.sleep(forTimeInterval: delay)
    }
    return next
  }

  func scan(ssid: String) -> WifiScanOutcome {
    let (handler, outcome) = withLock { () -> (
      ((String) -> WifiScanOutcome)?, WifiScanOutcome
    ) in
      _scanCalls.append(ssid)
      return (_scanHandler, _scanOutcome)
    }
    if let handler {
      return handler(ssid)
    }
    return outcome
  }

  func associate(
    network: WiFiNetworkRef,
    password: String
  ) -> WifiAssociateOutcome {
    let (handler, outcome) = withLock { () -> (
      ((WiFiNetworkRef, String) -> WifiAssociateOutcome)?, WifiAssociateOutcome
    ) in
      _associateCalls.append((network: network, password: password))
      return (_associateHandler, _associateOutcome)
    }
    if let handler {
      return handler(network, password)
    }
    return outcome
  }

  func disassociate() -> Bool {
    let (delay, result) = withLock { () -> (TimeInterval, Bool) in
      _disassociateCalls += 1
      return (_disassociateDelay, _disassociateResult)
    }
    if delay > 0 {
      Thread.sleep(forTimeInterval: delay)
    }
    return result
  }
}

/// Wi-Fi command layer: pure parsing of `networksetup` output, the exact argv
/// handed to the runner, the CoreWLAN abstraction, the outcome mapping and the
/// asynchronous channel dispatch.
///
/// No test starts a real association, reads real Wi-Fi state or calls
/// CoreWLAN: every command goes through a scripted runner and a fake
/// `WiFiManaging`.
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

  private func disassociateOutcome(
    _ outcome: WifiChannelOutcome
  ) -> (ok: Bool, stillAssociated: Bool)? {
    guard let payload = snapshot(outcome) else { return nil }
    guard
      let ok = payload["ok"] as? Bool,
      let still = payload["stillAssociated"] as? Bool
    else {
      return nil
    }
    return (ok, still)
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
      WifiCLI.outcome(
        status: 1,
        output: "This action requires administrator privileges."
      ),
      .adminRequired
    )
    XCTAssertEqual(
      WifiCLI.outcome(
        status: 1,
        output: "Could not find network Work."
      ),
      .notFound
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

  func testParseAcceptsTheFourCommands() {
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

    if case let .command(command) = WifiNetworkChannel.parse(
      method: "disassociate",
      arguments: nil
    ) {
      guard case .disassociate = command else {
        return XCTFail("disassociate")
      }
    } else {
      XCTFail("disassociate must parse into a command")
    }

    if case let .command(command) = WifiNetworkChannel.parse(
      method: "disassociate",
      arguments: [String: Any]()
    ) {
      guard case .disassociate = command else {
        return XCTFail("disassociate with empty arguments")
      }
    } else {
      XCTFail("disassociate with empty arguments must parse")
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
      ("disassociate", ["unexpected": true]),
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

  // MARK: - Capability command: CoreWLAN snapshot

  func testCapabilityUsesCoreWLANSnapshotWithoutRunningCommands() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        interfaceName: "en1",
        associated: true,
        ssid: "Work",
        ssidState: .known
      )
    )

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["interfaceName"] as? String, "en1")
    XCTAssertEqual(status?["associated"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "known")
    XCTAssertEqual(status?["ssid"] as? String, "Work")
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, false)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, true)
    XCTAssertEqual(status?["backend"] as? String, "corewlan")
    XCTAssertTrue(runner.calls.isEmpty, "CoreWLAN must not shell out")
    XCTAssertEqual(wifi.snapshotCalls, 1)
  }

  func testCapabilityReportsUnnamedWhenAssociatedWithoutReadableSSID() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        associated: true,
        ssid: "ShouldNeverBeEchoed",
        ssidState: .unnamed
      )
    )

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["associated"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "unnamed")
    XCTAssertNil(status?["ssid"], "unnamed must omit ssid")
    XCTAssertFalse(
      status?.keys.contains("ssid") ?? true,
      "ssid key must be absent, not null"
    )
    XCTAssertEqual(status?["canDisassociate"] as? Bool, true)
    XCTAssertEqual(status?["backend"] as? String, "corewlan")
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testCapabilityReportsNotAssociatedAndPoweredOff() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }

    let notAssociatedWifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        poweredOn: true,
        associated: false,
        ssid: nil,
        ssidState: .notAssociated
      )
    )
    let notAssociated = snapshot(
      WifiNetworkChannel.execute(
        .capability,
        runner: runner,
        wifi: notAssociatedWifi
      )
    )
    XCTAssertEqual(notAssociated?["supported"] as? Bool, true)
    XCTAssertEqual(notAssociated?["poweredOn"] as? Bool, true)
    XCTAssertEqual(notAssociated?["associated"] as? Bool, false)
    XCTAssertEqual(notAssociated?["ssidState"] as? String, "notAssociated")
    XCTAssertNil(notAssociated?["ssid"])
    XCTAssertEqual(notAssociated?["backend"] as? String, "corewlan")

    let offWifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        poweredOn: false,
        interfaceName: "en0",
        associated: false,
        ssid: nil,
        ssidState: .notAssociated
      )
    )
    let off = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: offWifi)
    )
    XCTAssertEqual(off?["supported"] as? Bool, true)
    XCTAssertEqual(off?["poweredOn"] as? Bool, false)
    XCTAssertEqual(off?["interfaceName"] as? String, "en0")
    XCTAssertEqual(off?["associated"] as? Bool, false)
    XCTAssertEqual(
      off?["ssidState"] as? String,
      "notAssociated",
      "Wi-Fi that is off is not associated with anything"
    )
    XCTAssertNil(off?["ssid"])
    XCTAssertEqual(off?["canDisassociate"] as? Bool, true)
    XCTAssertEqual(off?["backend"] as? String, "corewlan")
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testCapabilityReflectsAdministratorAndDisassociationFlags() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        interfaceName: nil,
        associated: true,
        ssid: nil,
        ssidState: .unnamed,
        adminRequiredForAssociation: true,
        canDisassociate: false,
        backend: "corewlan"
      )
    )

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["interfaceName"] as? String, "")
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, true)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unnamed")
    XCTAssertEqual(status?["backend"] as? String, "corewlan")
  }

  func testCapabilitySnapshotTimeoutReturnsUnsupportedUnknown() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(snapshot: coreSnapshot(ssid: "Work"))
    wifi.snapshotDelay = 0.25

    let started = Date()
    let outcome = WifiNetworkChannel.execute(
      .capability,
      runner: runner,
      wifi: wifi,
      queryTimeout: 0.05
    )
    let elapsed = Date().timeIntervalSince(started)

    let status = snapshot(outcome)
    XCTAssertEqual(status?["supported"] as? Bool, false)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
    XCTAssertTrue(runner.calls.isEmpty)
    XCTAssertLessThan(elapsed, 0.35)
  }

  func testCapabilityPreservesCoreWLANReadFailureAsUnknown() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let failure = CoreWLANWiFiManager.readFailureSnapshot(
      interfaceName: "en0",
      adminRequiredForAssociation: true
    )
    XCTAssertTrue(failure.supported)
    XCTAssertFalse(failure.poweredOn)
    XCTAssertFalse(failure.associated)
    XCTAssertEqual(failure.ssidState, .unknown)
    XCTAssertTrue(failure.canDisassociate)
    XCTAssertEqual(failure.backend, "corewlan")

    let wifi = FakeWiFiManager(snapshot: failure)
    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )
    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertEqual(status?["associated"] as? Bool, false)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, true)
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, true)
    XCTAssertNil(status?["ssid"])
    XCTAssertTrue(runner.calls.isEmpty)
  }

  // MARK: - Capability command: networksetup fallback

  func testCapabilityFallsBackToNetworksetupWhenCoreWLANIsUnavailable() {
    let runner = wifiRunner()
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["interfaceName"] as? String, "en0")
    XCTAssertEqual(status?["associated"] as? Bool, true)
    XCTAssertEqual(status?["ssidState"] as? String, "known")
    XCTAssertEqual(status?["ssid"] as? String, "Work")
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, false)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
    XCTAssertEqual(status?["backend"] as? String, "networksetup")
    XCTAssertEqual(runner.calls, [
      ["-listallhardwareports"],
      ["-getairportpower", "en0"],
      ["-getairportnetwork", "en0"],
    ])
    XCTAssertEqual(wifi.snapshotCalls, 1)
  }

  func testCapabilityWithoutAWiFiPortIsUnsupported() {
    let runner = wifiRunner(list: "Hardware Port: Ethernet\nDevice: en1\n")
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, false)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["interfaceName"] as? String, "")
    XCTAssertEqual(status?["associated"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertNil(status?["ssid"])
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, false)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
    XCTAssertEqual(status?["backend"] as? String, "none")
  }

  func testCapabilityReportsPoweredOffAsNotAssociated() {
    let runner = wifiRunner(power: "Wi-Fi Power (en0): Off\n")
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["interfaceName"] as? String, "en0")
    XCTAssertEqual(status?["associated"] as? Bool, false)
    XCTAssertEqual(
      status?["ssidState"] as? String,
      "notAssociated",
      "Wi-Fi that is off is not associated with anything"
    )
    XCTAssertNil(status?["ssid"])
    XCTAssertEqual(status?["adminRequiredForAssociation"] as? Bool, false)
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
    XCTAssertEqual(status?["backend"] as? String, "networksetup")
  }

  func testCapabilityKeepsARedactedSSIDUnknown() {
    let runner = wifiRunner(network: "<redacted>\n")
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, true)
    XCTAssertEqual(status?["poweredOn"] as? Bool, true)
    XCTAssertEqual(status?["associated"] as? Bool, false)
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertNil(status?["ssid"], "a redacted SSID is unknown, never echoed")
    XCTAssertEqual(status?["backend"] as? String, "networksetup")
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
  }

  func testCapabilityMapsAnAirPortNotAssociatedMessage() {
    let runner = wifiRunner(
      network: "You are not associated with an AirPort network.\n"
    )
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["ssidState"] as? String, "notAssociated")
    XCTAssertEqual(status?["associated"] as? Bool, false)
  }

  func testCapabilityDegradesWhenNetworksetupCannotLaunch() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(0, "", launchFailed: true)
    }
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let status = snapshot(
      WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(status?["supported"] as? Bool, false)
    XCTAssertEqual(status?["poweredOn"] as? Bool, false)
    XCTAssertEqual(status?["interfaceName"] as? String, "")
    XCTAssertEqual(status?["ssidState"] as? String, "unknown")
    XCTAssertEqual(status?["backend"] as? String, "none")
    XCTAssertEqual(status?["canDisassociate"] as? Bool, false)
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
      let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())
      let status = snapshot(
        WifiNetworkChannel.execute(.capability, runner: runner, wifi: wifi)
      )
      XCTAssertEqual(status?["supported"] as? Bool, false, name)
      XCTAssertEqual(status?["poweredOn"] as? Bool, false, name)
      XCTAssertEqual(status?["ssidState"] as? String, "unknown", name)
      XCTAssertEqual(status?["backend"] as? String, "none", name)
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

  // MARK: - disassociate command

  func testDisassociateCallsCoreWLANAndReportsFreshAssociation() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        associated: false,
        ssid: nil,
        ssidState: .notAssociated
      )
    )

    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(outcome?.ok, true)
    XCTAssertEqual(outcome?.stillAssociated, false)
    XCTAssertEqual(wifi.snapshotCalls, 1)
    XCTAssertEqual(wifi.disassociateCalls, 1)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testDisassociateReportsStillAssociatedWhenFreshSnapshotIsStillAssociated() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(associated: true, ssid: nil, ssidState: .unnamed)
    )

    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(outcome?.ok, true)
    XCTAssertEqual(outcome?.stillAssociated, true)
    XCTAssertEqual(wifi.disassociateCalls, 1)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testDisassociateReportsBackendFailure() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(associated: false, ssid: nil, ssidState: .notAssociated),
      disassociateResult: false
    )

    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(outcome?.ok, false)
    XCTAssertEqual(outcome?.stillAssociated, false)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testDisassociateTimeoutFailsClosed() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(associated: false, ssid: nil, ssidState: .notAssociated)
    )
    wifi.disassociateDelay = 0.25

    let started = Date()
    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(
        .disassociate,
        runner: runner,
        wifi: wifi,
        queryTimeout: 0.05
      )
    )
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(outcome?.ok, false)
    XCTAssertEqual(outcome?.stillAssociated, true)
    XCTAssertEqual(wifi.disassociateCalls, 1)
    XCTAssertEqual(wifi.snapshotCalls, 0)
    XCTAssertTrue(runner.calls.isEmpty)
    XCTAssertLessThan(elapsed, 0.35)
  }

  func testDisassociateSnapshotTimeoutFailsClosed() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(associated: false, ssid: nil, ssidState: .notAssociated)
    )
    wifi.snapshotDelay = 0.25

    let started = Date()
    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(
        .disassociate,
        runner: runner,
        wifi: wifi,
        queryTimeout: 0.05
      )
    )
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(outcome?.ok, true)
    XCTAssertEqual(outcome?.stillAssociated, true)
    XCTAssertEqual(wifi.disassociateCalls, 1)
    XCTAssertTrue(runner.calls.isEmpty)
    XCTAssertLessThan(elapsed, 0.35)
  }

  func testDisassociateUnknownFreshSnapshotStaysConservative() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        associated: false,
        ssid: nil,
        ssidState: .unknown
      )
    )
    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )
    XCTAssertEqual(outcome?.ok, true)
    XCTAssertEqual(
      outcome?.stillAssociated,
      true,
      "unknown read state must not prove the hotspot was left"
    )
  }

  func testDisassociateFallsBackToNetworksetupWhenCoreWLANUnavailable() {
    let runner = wifiRunner(network: "Current Wi-Fi Network: Work\n")
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )

    XCTAssertEqual(outcome?.ok, false)
    XCTAssertEqual(
      outcome?.stillAssociated,
      true,
      "a readable CLI SSID is the conservative still-associated signal"
    )
    XCTAssertEqual(
      wifi.disassociateCalls,
      1,
      "the backend call still runs before the conservative CLI check"
    )
    XCTAssertEqual(runner.calls, [
      ["-listallhardwareports"],
      ["-getairportpower", "en0"],
      ["-getairportnetwork", "en0"],
    ])

    let notAssociatedRunner = wifiRunner(
      network: "You are not associated with an AirPort network.\n"
    )
    let notAssociatedWifi = FakeWiFiManager(snapshot: unsupportedSnapshot())
    let notAssociated = disassociateOutcome(
      WifiNetworkChannel.execute(
        .disassociate,
        runner: notAssociatedRunner,
        wifi: notAssociatedWifi
      )
    )
    XCTAssertEqual(notAssociated?.ok, false)
    XCTAssertEqual(notAssociated?.stillAssociated, false)
  }

  func testDisassociateCLIRedactedStaysConservative() {
    let runner = wifiRunner(network: "<redacted>\n")
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())
    let outcome = disassociateOutcome(
      WifiNetworkChannel.execute(.disassociate, runner: runner, wifi: wifi)
    )
    XCTAssertEqual(outcome?.ok, false)
    XCTAssertEqual(outcome?.stillAssociated, true)
  }

  // MARK: - joinHidden command: CoreWLAN path

  func testJoinHiddenUsesTargetedScanAndAssociatesWithPassword() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let network = FakeNetworkRef()
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([network]),
      associateOutcome: .success
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "s3cret"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(wifi.scanCalls, ["Work"])
    XCTAssertEqual(wifi.associateCalls.count, 1)
    XCTAssertTrue(
      (wifi.associateCalls.first?.network as AnyObject) === (network as AnyObject)
    )
    XCTAssertEqual(wifi.associateCalls.first?.password, "s3cret")
    XCTAssertTrue(runner.calls.isEmpty, "successful CoreWLAN join must not run commands")
    XCTAssertFalse(
      (stringOutcome(outcome) ?? "").contains("s3cret"),
      "the reply must never echo the password"
    )
    XCTAssertFalse(
      (stringOutcome(outcome) ?? "").contains("Work"),
      "the reply must never echo the SSID"
    )
  }

  func testJoinHiddenFallsBackToNetworksetupWhenScanIsEmpty() {
    let runner = wifiRunner(
      setResult: wifiResult(0, "You are now connected to \"Work\".\n")
    )
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "s3cret"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(
      runner.calls,
      [["-setairportnetwork", "en0", "Work", "s3cret"]]
    )
    XCTAssertTrue(wifi.associateCalls.isEmpty, "no network to associate")
    XCTAssertFalse(
      (stringOutcome(outcome) ?? "").contains("s3cret")
    )
  }

  func testJoinHiddenOmitsAnEmptyPasswordOnTheFallbackPath() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: ""),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls, [["-setairportnetwork", "en0", "Work"]])
  }

  func testJoinHiddenDiscoversInterfaceWhenSnapshotHasNoName() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: nil),
      scanOutcome: .networks([])
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls, [
      ["-listallhardwareports"],
      ["-setairportnetwork", "en0", "Work", "pw"],
    ])
  }

  func testJoinHiddenFallsBackWhenCoreWLANAssociationFails() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let network = FakeNetworkRef()
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([network]),
      associateOutcome: .failure(.failed)
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(wifi.associateCalls.count, 1)
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work", "pw"])
  }

  func testJoinHiddenFallsBackWhenCoreWLANAssociationIsPermissionDenied() {
    let runner = wifiRunner(
      setResult: wifiResult(
        1,
        "You are not authorized to change your network settings."
      )
    )
    let network = FakeNetworkRef()
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([network]),
      associateOutcome: .failure(.permissionDenied)
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "permissionDenied")
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work", "pw"])
  }

  func testJoinHiddenReturnsAdminRequiredFromAssociationFailureWithoutFallback() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let network = FakeNetworkRef()
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([network]),
      associateOutcome: .failure(.adminRequired)
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "adminRequired")
    XCTAssertEqual(wifi.associateCalls.count, 1)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testJoinHiddenFallsBackWhenTargetedScanFails() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .failure(.permissionDenied)
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work", "pw"])
  }

  func testJoinHiddenReturnsWifiOffWhenCoreWLANInterfaceIsOff() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(
        poweredOn: false,
        associated: false,
        ssid: nil,
        ssidState: .notAssociated
      )
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "wifiOff")
    XCTAssertTrue(wifi.scanCalls.isEmpty)
    XCTAssertTrue(wifi.associateCalls.isEmpty)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testJoinHiddenFailsOnUnknownReadFailureInsteadOfWifiOff() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let failure = CoreWLANWiFiManager.readFailureSnapshot(
      interfaceName: "en0",
      adminRequiredForAssociation: false
    )
    let wifi = FakeWiFiManager(snapshot: failure)
    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )
    XCTAssertEqual(stringOutcome(outcome), "failed")
    XCTAssertTrue(wifi.scanCalls.isEmpty)
    XCTAssertTrue(wifi.associateCalls.isEmpty)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testJoinHiddenReturnsAdminRequiredWhenSnapshotRequiresAdministrator() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(adminRequiredForAssociation: true)
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "adminRequired")
    XCTAssertTrue(wifi.scanCalls.isEmpty)
    XCTAssertTrue(wifi.associateCalls.isEmpty)
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testJoinHiddenFallsBackToNotCapableWhenFallbackInterfaceIsUnknown() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(0, "", launchFailed: true)
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: nil),
      scanOutcome: .networks([])
    )

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi
    )

    XCTAssertEqual(stringOutcome(outcome), "notCapable")
    XCTAssertEqual(runner.calls, [["-listallhardwareports"]])
  }

  func testJoinHiddenScanTimeoutFallsBackWithinBudget() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )
    wifi.setScanHandler { _ in
      Thread.sleep(forTimeInterval: 0.5)
      return .networks([])
    }

    let started = Date()
    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi,
      scanTimeout: 0.05,
      associateTimeout: 1
    )
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work", "pw"])
    XCTAssertLessThan(elapsed, 0.35, "the scan timeout must not await the call")
    XCTAssertEqual(wifi.scanCalls, ["Work"])
  }

  func testJoinHiddenAssociateTimeoutFailsWithoutConcurrentFallback() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let network = FakeNetworkRef()
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([network]),
      associateOutcome: .success
    )
    wifi.setAssociateHandler { _, _ in
      Thread.sleep(forTimeInterval: 0.5)
      return .success
    }

    let started = Date()
    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi,
      scanTimeout: 1,
      associateTimeout: 0.05
    )
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(stringOutcome(outcome), "failed")
    XCTAssertTrue(
      runner.calls.isEmpty,
      "an abandoned CoreWLAN associate must never race a CLI fallback"
    )
    XCTAssertLessThan(
      elapsed,
      0.35,
      "the associate timeout must not await the call"
    )
    XCTAssertEqual(wifi.associateCalls.count, 1)
  }

  func testJoinHiddenShareDeadlineAcrossScanFallbackAndCommands() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )
    wifi.setScanHandler { _ in
      Thread.sleep(forTimeInterval: 0.25)
      return .networks([])
    }

    let started = Date()
    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi,
      joinTimeout: 0.05,
      scanTimeout: 1,
      associateTimeout: 1
    )
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(stringOutcome(outcome), "failed")
    XCTAssertTrue(
      runner.calls.isEmpty,
      "budget exhaustion after the scan must not start CLI commands"
    )
    XCTAssertLessThan(elapsed, 0.35)
  }

  func testJoinHiddenFallbackReceivesOnlyTheRemainingBudget() {
    let runner = ScriptedRunner { arguments, timeout in
      if arguments.first == "-setairportnetwork" {
        XCTAssertLessThanOrEqual(timeout, 0.4)
        return wifiResult(0, "")
      }
      return wifiResult(1, "unexpected command")
    }
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )
    wifi.setScanHandler { _ in
      Thread.sleep(forTimeInterval: 0.1)
      return .networks([])
    }

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "pw"),
      runner: runner,
      wifi: wifi,
      joinTimeout: 0.4,
      scanTimeout: 1,
      associateTimeout: 1
    )

    XCTAssertEqual(stringOutcome(outcome), "joined")
    XCTAssertEqual(runner.calls, [["-setairportnetwork", "en0", "Work", "pw"]])
    XCTAssertEqual(runner.timeouts.count, 1)
    XCTAssertLessThanOrEqual(runner.timeouts[0], 0.4)
  }

  // MARK: - joinHidden command: networksetup path

  func testJoinHiddenViaCLIPassesThePasswordOnlyWhenPresent() {
    let runner = wifiRunner(
      setResult: wifiResult(0, "You are now connected to \"Work\".\n")
    )
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: "s3cret"),
      runner: runner,
      wifi: wifi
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
    XCTAssertFalse(
      (stringOutcome(outcome) ?? "").contains("Work"),
      "the reply must never echo the SSID"
    )
  }

  func testJoinHiddenViaCLIOmitsAnEmptyPassword() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(snapshot: unsupportedSnapshot())

    let outcome = WifiNetworkChannel.execute(
      .joinHidden(ssid: "Work", password: ""),
      runner: runner,
      wifi: wifi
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
          runner: poweredOff,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "wifiOff",
      "a Wi-Fi port that is explicitly off is reported as wifiOff"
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
          runner: noPort,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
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
          runner: cannotLaunch,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "notCapable"
    )

    let unreadablePower = wifiRunner(
      power: "Wi-Fi Power (en0): Unclear\n",
      setResult: wifiResult(0, "")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: unreadablePower,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "notCapable"
    )
  }

  func testJoinHiddenViaCLIMapsPermissionAndFailureOutputs() {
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
          runner: denied,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "permissionDenied"
    )

    let notFound = wifiRunner(
      setResult: wifiResult(1, "Could not find network Work.")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: notFound,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "notFound"
    )

    let admin = wifiRunner(
      setResult: wifiResult(
        1,
        "This action requires administrator privileges."
      )
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: admin,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "adminRequired"
    )

    let failed = wifiRunner(
      setResult: wifiResult(1, "Error: something went wrong")
    )
    XCTAssertEqual(
      stringOutcome(
        WifiNetworkChannel.execute(
          .joinHidden(ssid: "Work", password: "pw"),
          runner: failed,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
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
          runner: cannotLaunch,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      "failed"
    )
  }

  // MARK: - associateSaved command

  func testAssociateSavedOnlyReportsSuccessForACleanZeroExit() {
    let ok = wifiRunner(setResult: wifiResult(0, ""))
    let okWifi = FakeWiFiManager(snapshot: unsupportedSnapshot())
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(
          .associateSaved(ssid: "Home"),
          runner: ok,
          wifi: okWifi
        )
      ),
      true
    )
    XCTAssertEqual(ok.calls.last, ["-setairportnetwork", "en0", "Home"])
    XCTAssertEqual(
      okWifi.snapshotCalls,
      0,
      "associateSaved keeps its networksetup-only path"
    )

    let notFound = wifiRunner(
      setResult: wifiResult(0, "Could not find network Home.")
    )
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(
          .associateSaved(ssid: "Home"),
          runner: notFound,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      false
    )

    let error = wifiRunner(setResult: wifiResult(1, "Error: association failed"))
    XCTAssertEqual(
      boolOutcome(
        WifiNetworkChannel.execute(
          .associateSaved(ssid: "Home"),
          runner: error,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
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
          runner: cannotLaunch,
          wifi: FakeWiFiManager(snapshot: unsupportedSnapshot())
        )
      ),
      false
    )
  }

  // MARK: - App-hosted RunnerTests isolation

  func testAppHostedRunnerTestsUseDisabledWifiAndCommandRunner() {
    XCTAssertTrue(
      MainFlutterWindow.isRunningUnderXCTest,
      "RunnerTests run inside the app host and must trip the guard"
    )
    let manager = MainFlutterWindow.defaultWifiManager()
    XCTAssertTrue(manager is DisabledWiFiManager)
    XCTAssertFalse(manager.snapshot().supported)
    if case .failure(.failed) = manager.scan(ssid: "Work") {
      // expected fail-closed scan
    } else {
      XCTFail("the disabled manager must fail scans")
    }
    XCTAssertFalse(manager.disassociate())

    let runner = MainFlutterWindow.defaultWifiCommandRunner()
    XCTAssertTrue(runner is DisabledWifiCommandRunner)
    let result = runner.run(["-listallhardwareports"], timeout: 1)
    XCTAssertTrue(result.launchFailed)
    XCTAssertEqual(result.status, -1)
    XCTAssertEqual(result.output, "")
  }

  // MARK: - Asynchronous dispatch

  func testDispatchRunsTheCommandOffTheCallingThread() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(snapshot: coreSnapshot(ssid: "Work"))
    wifi.snapshotDelay = 0.2
    let channel = WifiNetworkChannel(
      runner: runner,
      wifi: wifi,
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
    XCTAssertEqual(status?["backend"] as? String, "corewlan")
    XCTAssertEqual(wifi.snapshotCalls, 1)
    XCTAssertTrue(runner.calls.isEmpty, "the fake backend must never run commands")
  }

  func testDispatchUsesTheInjectedScanTimeout() {
    let runner = wifiRunner(setResult: wifiResult(0, ""))
    let wifi = FakeWiFiManager(
      snapshot: coreSnapshot(interfaceName: "en0"),
      scanOutcome: .networks([])
    )
    wifi.setScanHandler { _ in
      Thread.sleep(forTimeInterval: 0.5)
      return .networks([])
    }
    let channel = WifiNetworkChannel(
      runner: runner,
      wifi: wifi,
      scanTimeout: 0.05,
      associateTimeout: 1,
      workQueue: DispatchQueue(label: "test.wifi.work"),
      callbackQueue: DispatchQueue(label: "test.wifi.callback")
    )
    let lock = NSLock()
    var outcomes: [WifiChannelOutcome] = []
    let done = expectation(description: "completion")
    let started = Date()

    channel.dispatch(
      method: "joinHidden",
      arguments: ["ssid": "Work", "password": "pw"]
    ) { outcome in
      lock.lock()
      outcomes.append(outcome)
      lock.unlock()
      done.fulfill()
    }

    wait(for: [done], timeout: 5)
    let elapsed = Date().timeIntervalSince(started)
    lock.lock()
    let first = outcomes.first
    lock.unlock()

    XCTAssertLessThan(elapsed, 0.35, "the injected scan timeout must be used")
    XCTAssertEqual(stringOutcome(first ?? .notImplemented), "joined")
    XCTAssertEqual(runner.calls.last, ["-setairportnetwork", "en0", "Work", "pw"])
  }

  func testInvalidRequestsCompleteSynchronously() {
    let runner = ScriptedRunner { _, _ in
      wifiResult(1, "must not run")
    }
    let wifi = FakeWiFiManager(snapshot: coreSnapshot())
    let channel = WifiNetworkChannel(
      runner: runner,
      wifi: wifi,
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

    channel.dispatch(
      method: "disassociate",
      arguments: ["unexpected": true]
    ) { outcomes.append($0) }
    XCTAssertEqual(outcomes.count, 3)
    if case .badArguments = outcomes[2] {
      // Expected.
    } else {
      XCTFail("disassociate arguments must be rejected")
    }

    XCTAssertTrue(runner.calls.isEmpty, "invalid requests never reach the runner")
    XCTAssertEqual(wifi.snapshotCalls, 0)
    XCTAssertEqual(wifi.disassociateCalls, 0)
  }
}
