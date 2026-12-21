// Regression test for the Wi-Fi command runner's timeout branch when a child
// ignores SIGTERM.
//
// Contract (`soundcore/wifi` native channel): every `networksetup` invocation
// has a hard 5 s / 20 s ceiling; when the budget expires the child is
// terminated and the call returns `status = -1` so the channel's completion
// fires and the serial work queue moves on to the next `soundcore/wifi`
// request. `terminate()` only sends SIGTERM, so a child that ignores SIGTERM
// must still be bounded (for example by escalating to SIGKILL) instead of
// stalling the private serial `workQueue` and every later capability /
// joinHidden / associateSaved call queued behind it.
//
// How it runs: the test copies `WifiNetworkChannel.swift` verbatim into a
// throwaway directory (stubbing the four Flutter types it imports and
// redirecting only the `networksetup` executable path to a synthetic shell
// script), compiles it with `swiftc`, and drives the real
// `WifiCommandRunner` and `WifiNetworkChannel.dispatch`/`execute` code from a
// small command-line driver. No real `networksetup`, Wi-Fi state, network,
// audio device or repository file is touched.
//
// The synthetic script ignores SIGTERM; its first `-listallhardwareports`
// invocation hangs, which is the scenario the timeout branch exists for.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _pathAnchor = 'URL(fileURLWithPath: WifiCLI.networksetup)';

void main() {
  late Directory dir;
  late File fakeNetworksetup;
  late File pidFile;
  late File counterFile;
  late String source;

  void killRecordedChildren() {
    if (!pidFile.existsSync()) return;
    for (final line in pidFile.readAsLinesSync()) {
      final pid = int.tryParse(line.trim());
      if (pid != null) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
  }

  ProcessResult runHarness(String mode) {
    if (pidFile.existsSync()) pidFile.deleteSync();
    return Process.runSync(
      '${dir.path}/harness',
      <String>[mode],
      environment: <String, String>{
        'WIFI_FAKE_NETWORKSETUP': fakeNetworksetup.path,
        'WIFI_FAKE_PIDFILE': pidFile.path,
        'WIFI_FAKE_COUNTER': counterFile.path,
      },
    );
  }

  setUpAll(() {
    // `flutter test` runs from the package root (`soundcore-manager`).
    source =
        File('macos/Runner/Wifi/WifiNetworkChannel.swift').readAsStringSync();
    expect(
      source,
      contains('import FlutterMacOS'),
      reason: 'the channel source must be the Flutter macOS implementation',
    );
    expect(
      _pathAnchor.allMatches(source).length,
      1,
      reason: 'the runner executable line is the single seam the harness '
          'redirects to the synthetic child; update the anchor if it moved',
    );

    dir = Directory.systemTemp.createTempSync('wifi_command_timeout_');
    pidFile = File('${dir.path}/pids.txt');
    counterFile = File('${dir.path}/counter.txt');

    fakeNetworksetup = File('${dir.path}/fake-networksetup');
    fakeNetworksetup.writeAsStringSync(_fakeNetworksetup);
    final chmod = Process.runSync('chmod', <String>['+x', fakeNetworksetup.path]);
    expect(chmod.exitCode, 0, reason: 'chmod failed: ${chmod.stderr}');

    final harnessFile = File('${dir.path}/harness.swift');
    harnessFile.writeAsStringSync(_buildHarness(source));

    final build = Process.runSync('swiftc', <String>[
      '-swift-version',
      '5',
      '-o',
      '${dir.path}/harness',
      harnessFile.path,
    ]);
    expect(
      build.exitCode,
      0,
      reason: 'the extracted Wi-Fi channel harness did not compile:\n'
          '${build.stdout}\n${build.stderr}',
    );
  });

  tearDownAll(() {
    killRecordedChildren();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {
      // Best-effort cleanup of the throwaway directory.
    }
  });

  test(
    'a child that ignores SIGTERM must not exceed the command timeout budget',
    () {
      try {
        final result = runHarness('runner');
        expect(
          result.exitCode,
          0,
          reason: 'WifiCommandRunner.run(_, timeout: 0.3) must return within '
              'a bounded grace period with status = -1 when the child ignores '
              'SIGTERM; harness said:\n${result.stdout}\n${result.stderr}',
        );
        expect(result.stdout, contains('CORRECT BEHAVIOR'));
      } finally {
        killRecordedChildren();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a stuck command must not block later capability calls on the serial work queue',
    () {
      try {
        if (counterFile.existsSync()) counterFile.deleteSync();
        final result = runHarness('channel');
        expect(
          result.exitCode,
          0,
          reason: 'two queued capability calls must both complete even when '
              'the first -listallhardwareports child ignores SIGTERM; the '
              'first must degrade to unsupported and the second must run '
              'after it; harness said:\n${result.stdout}\n${result.stderr}',
        );
        expect(result.stdout, contains('CORRECT BEHAVIOR'));
      } finally {
        killRecordedChildren();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

String _buildHarness(String original) {
  final body = original.replaceFirst('import FlutterMacOS\n', '');
  final withSeam = body.replaceAll(
    _pathAnchor,
    'URL(fileURLWithPath: '
        'ProcessInfo.processInfo.environment["WIFI_FAKE_NETWORKSETUP"] '
        '?? WifiCLI.networksetup)',
  );
  expect(withSeam, isNot(equals(body)), reason: 'path seam was not applied');
  return '$_flutterStubs\n$withSeam\n$_driver';
}

const String _flutterStubs = r'''
// Minimal stand-ins for the four Flutter types the channel file imports. The
// channel logic under test never touches them; `install(messenger:)` is only
// compiled, never called.
typealias FlutterBinaryMessenger = AnyObject
final class FlutterMethodCall {
  var method: String = ""
  var arguments: Any?
}
let FlutterMethodNotImplemented = NSObject()
struct FlutterError {
  init(code: String, message: String?, details: Any?) {}
}
final class FlutterMethodChannel {
  init(name: String, binaryMessenger: FlutterBinaryMessenger) {}
  func setMethodCallHandler(
    _ handler: @escaping (FlutterMethodCall, @escaping (Any?) -> Void) -> Void
  ) {}
}
''';

const String _fakeNetworksetup = r'''#!/bin/sh
# Record our pid so the harness can SIGKILL us after observing the hang.
echo "$$" >> "$WIFI_FAKE_PIDFILE"
# Ignore SIGTERM: this is the child state that exposes the unbounded
# waitUntilExit() in the runner's timeout branch.
trap '' TERM
if [ "$1" = "hang" ]; then
  while :; do sleep 1; done
fi
if [ "$1" = "-listallhardwareports" ]; then
  n=0
  if [ -f "$WIFI_FAKE_COUNTER" ]; then n=$(cat "$WIFI_FAKE_COUNTER"); fi
  n=$((n + 1))
  echo "$n" > "$WIFI_FAKE_COUNTER"
  # The first list call hangs; later calls answer normally so a second
  # capability request can prove the serial queue recovered.
  if [ "$n" -eq 1 ]; then
    while :; do sleep 1; done
  fi
  printf 'Hardware Port: Wi-Fi\nDevice: en0\n'
  exit 0
fi
if [ "$1" = "-getairportpower" ]; then
  printf 'Wi-Fi Power (en0): On\n'
  exit 0
fi
if [ "$1" = "-getairportnetwork" ]; then
  printf 'Current Wi-Fi Network: Work\n'
  exit 0
fi
exit 1
''';

const String _driver = r'''
// MARK: - Driver
let env = ProcessInfo.processInfo.environment
let pidFile = env["WIFI_FAKE_PIDFILE"]!

func emit(_ line: String) {
  FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

func killFakeChildren() {
  guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8)
  else { return }
  for line in text.split(whereSeparator: \.isNewline) {
    if let pid = Int32(line.trimmingCharacters(in: .whitespaces)) {
      kill(pid, SIGKILL)
    }
  }
}

func fail(_ message: String) -> Never {
  emit("FAIL: \(message)")
  killFakeChildren()
  exit(1)
}

func scenarioRunner() {
  let lock = NSLock()
  var result: WifiCommandResult?
  let done = DispatchSemaphore(value: 0)
  let started = Date()
  DispatchQueue.global(qos: .userInitiated).async {
    let r = WifiCommandRunner().run(["hang"], timeout: 0.3)
    lock.lock()
    result = r
    lock.unlock()
    done.signal()
  }
  if done.wait(timeout: .now() + 4.0) == .timedOut {
    fail("WifiCommandRunner.run did not return within 4 s for a 0.3 s "
      + "budget when the child ignores SIGTERM")
  }
  let elapsed = Date().timeIntervalSince(started)
  lock.lock()
  let r = result
  lock.unlock()
  guard let r else { fail("WifiCommandRunner.run returned no result") }
  guard r.status == -1, !r.launchFailed else {
    fail("expected timeout shape status=-1 launchFailed=false, got "
      + "status=\(r.status) launchFailed=\(r.launchFailed)")
  }
  guard elapsed < 4.0 else {
    fail("timeout branch took \(elapsed) s for a 0.3 s budget")
  }
  let pidText = (try? String(contentsOfFile: pidFile, encoding: .utf8)) ?? ""
  let pids = pidText.split(whereSeparator: \.isNewline).compactMap {
    Int32($0.trimmingCharacters(in: .whitespaces))
  }
  guard let childPid = pids.last else {
    fail("the fake child did not record its pid")
  }
  if kill(childPid, 0) == 0 {
    fail("timed-out child pid \(childPid) still exists after the runner returned; the timeout branch did not reap it")
  }
  killFakeChildren()
  emit("CORRECT BEHAVIOR runner returned status=-1 in "
    + "\(String(format: "%.2f", elapsed)) s")
}

func snapshotDict(_ outcome: WifiChannelOutcome) -> [String: Any]? {
  if case let .success(value) = outcome { return value as? [String: Any] }
  return nil
}

/// Exercises the networksetup fallback path without touching CoreWLAN: the
/// snapshot reports unsupported, so the channel falls back to the CLI runner
/// whose timeout branch this harness is testing.
final class CLIOnlyWifi: WiFiManaging {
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
  func scan(ssid: String) -> WifiScanOutcome { .failure(.notFound) }
  func associate(
    network: WiFiNetworkRef,
    password: String
  ) -> WifiAssociateOutcome { .failure(.notFound) }
  func disassociate() -> Bool { false }
}

func scenarioChannel() {
  let lock = NSLock()
  var outcomes: [WifiChannelOutcome] = []
  let cb = DispatchQueue(label: "wifi.command.timeout.callback")
  // Production defaults: real WifiCommandRunner and the private serial work
  // queue created by WifiNetworkChannel.init; the injected fake only reports
  // no CoreWLAN interface so the CLI fallback is tested deterministically.
  let channel = WifiNetworkChannel(wifi: CLIOnlyWifi(), callbackQueue: cb)
  let both = DispatchGroup()
  let started = Date()

  both.enter()
  channel.dispatch(method: "capability", arguments: nil) { outcome in
    lock.lock()
    outcomes.append(outcome)
    lock.unlock()
    both.leave()
  }
  both.enter()
  channel.dispatch(method: "capability", arguments: nil) { outcome in
    lock.lock()
    outcomes.append(outcome)
    lock.unlock()
    both.leave()
  }

  if both.wait(timeout: .now() + 10.0) == .timedOut {
    lock.lock()
    let n = outcomes.count
    lock.unlock()
    fail("two queued capability calls did not both complete within 10 s "
      + "(completed=\(n)); a timed-out child that ignores SIGTERM blocked "
      + "the serial workQueue")
  }
  let elapsed = Date().timeIntervalSince(started)
  lock.lock()
  let got = outcomes
  lock.unlock()
  guard got.count == 2 else {
    fail("expected exactly 2 completions, got \(got.count)")
  }
  guard let first = snapshotDict(got[0]) else {
    fail("first completion was not a snapshot: \(got[0])")
  }
  guard let second = snapshotDict(got[1]) else {
    fail("second completion was not a snapshot: \(got[1])")
  }
  guard (first["supported"] as? Bool) == false,
        (first["poweredOn"] as? Bool) == false,
        (first["ssidState"] as? String) == "unknown" else {
    fail("first (timed-out) capability must degrade to unsupported/unknown, "
      + "got \(first)")
  }
  guard (second["supported"] as? Bool) == true,
        (second["poweredOn"] as? Bool) == true,
        (second["ssidState"] as? String) == "known",
        (second["ssid"] as? String) == "Work" else {
    fail("queued second capability must run after the first times out, "
      + "got \(second)")
  }
  killFakeChildren()
  emit("CORRECT BEHAVIOR both capability calls completed in "
    + "\(String(format: "%.2f", elapsed)) s")
}

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "runner"
switch mode {
case "runner": scenarioRunner()
case "channel": scenarioChannel()
default: fail("unknown mode \(mode)")
}
''';
