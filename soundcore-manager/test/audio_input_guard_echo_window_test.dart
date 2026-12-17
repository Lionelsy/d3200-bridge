// Regression test for the default-input guard's own-switch echo window.
//
// Contract requirement: after the guard records its own write
// (`lastOwnSwitchAt`), foreign default-input readings inside the 2.0 s settle
// window are ignored until either (a) a confirmed own reading arrives (`if
// ours` clears `lastOwnSwitchAt`) or (b) the 2.0 s window expires. A
// device-list change is the normal way a foreign reading acquires attribution;
// it must not cut the echo window short. Otherwise one restore followed by
// repeated device-list events and foreign readings inside the same 2.0 s
// window restores again on every event, and four such restores trip the 60 s
// breaker.
//
// The pure `AudioInputGuard` lives in the macOS Runner target. This test
// compiles the real `AudioInputMonitor.swift` with a small Swift driver and
// asserts the guard behavior. It cannot prove real HAL notification timing or
// the actual default-input write; those need a deployed machine. It pins the
// pure decision engine that the monitor's evaluation path calls.
//
// `flutter test` runs from the package root (soundcore-manager), so the
// product source is `macos/Runner/AudioInput/AudioInputMonitor.swift`.
// The test writes only to a temp dir.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a device-list change must not cut the own-switch echo window short',
      () async {
    final source =
        File('macos/Runner/AudioInput/AudioInputMonitor.swift')
            .readAsStringSync();

    final dir = await Directory.systemTemp.createTemp('guard_echo_window_');
    try {
      File('${dir.path}/AudioInputMonitor.swift').writeAsStringSync(source);
      File('${dir.path}/main.swift').writeAsStringSync(_harness);
      final binary = '${dir.path}/guard_echo_harness';

      final compile = await Process.run('swiftc', [
        '-swift-version',
        '5',
        '${dir.path}/main.swift',
        '${dir.path}/AudioInputMonitor.swift',
        '-o',
        binary,
        '-framework',
        'CoreAudio',
        '-framework',
        'Foundation',
      ]);
      expect(
        compile.exitCode,
        0,
        reason: 'swiftc failed:\n${compile.stdout}\n${compile.stderr}',
      );

      final run = await Process.run(binary, const []);
      final output = '${run.stdout}${run.stderr}';
      expect(
        run.exitCode,
        0,
        reason: 'the guard broke the own-switch echo window:\n$output',
      );
      expect(output, contains('GUARD ECHO WINDOW: PASS'));
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });
}

const String _harness = r'''
import CoreAudio
import Foundation

private var failures = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
  if condition {
    print("PASS  \(name)")
  } else {
    failures += 1
    print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
  }
}

private let virtualDevice: AudioDeviceID = 42
private let otherDevice: AudioDeviceID = 99

private func status(
  pluginInstalled: Bool = true,
  deviceID: AudioDeviceID?,
  isDefault: Bool?,
  defaultDeviceID: AudioDeviceID?
) -> AudioInputStatus {
  var value = AudioInputStatus.unsupported
  value.supported = true
  value.pluginInstalled = pluginInstalled
  value.deviceID = deviceID
  value.isDefault = isDefault
  value.defaultInputName = nil
  value.defaultDeviceID = defaultDeviceID
  return value
}

private func ours() -> AudioInputStatus {
  status(
    deviceID: virtualDevice,
    isDefault: true,
    defaultDeviceID: virtualDevice
  )
}

private func otherDefault() -> AudioInputStatus {
  status(
    deviceID: virtualDevice,
    isDefault: false,
    defaultDeviceID: otherDevice
  )
}

private func settled(_ value: AudioInputStatus) -> AudioInputGuard.Event {
  .settled(AudioInputGuard.Reading(status: value, appearedDeviceIDs: []))
}

private func isNone(_ decision: AudioInputGuard.Decision) -> Bool {
  if case .none = decision.action { return true }
  return false
}

private func isRestore(_ decision: AudioInputGuard.Decision) -> Bool {
  if case .restore = decision.action { return true }
  return false
}

private func actionName(_ decision: AudioInputGuard.Decision) -> String {
  isRestore(decision) ? "restore" : "none"
}

private func armedEngine() -> AudioInputGuard {
  var engine = AudioInputGuard()
  _ = engine.apply(.enabledChanged(true), at: 0)
  _ = engine.apply(settled(ours()), at: 0.1)
  return engine
}

// Scenario A: a device-list change inside the 2.0 s own-switch window is a
// fresh system event for attribution but must not end the echo suppression.
var engine = armedEngine()
_ = engine.apply(.deviceListChanged, at: 1.0)
let first = engine.apply(settled(otherDefault()), at: 1.1)
check(
  "setup: an attributed foreign reading restores once",
  isRestore(first) && !first.isPaused && !first.didTripBreaker,
  "\(actionName(first)) paused=\(first.isPaused) tripped=\(first.didTripBreaker)"
)

let echoWithoutListChange = engine.apply(settled(otherDefault()), at: 1.4)
check(
  "a foreign echo without a new list change is ignored",
  isNone(echoWithoutListChange),
  "\(actionName(echoWithoutListChange))"
)

// The new device-list change at 1.5 is 0.4 s after the restore, and the
// reading at 1.6 is 0.5 s after it: still inside the 2.0 s echo window.
_ = engine.apply(.deviceListChanged, at: 1.5)
let echoAfterListChange = engine.apply(settled(otherDefault()), at: 1.6)
check(
  "a device-list change must not cut the own-switch echo window",
  isNone(echoAfterListChange),
  "t=1.6 (0.5 s after restore): \(actionName(echoAfterListChange))"
)

// Repeated device-list events + foreign readings inside the same 2.0 s
// window: each must stay ignored, none may restore or trip the breaker.
var restoreCount = isRestore(echoAfterListChange) ? 1 : 0
var tripped = echoAfterListChange.didTripBreaker
var paused = echoAfterListChange.isPaused
for step in 0..<3 {
  let listTime = 1.8 + Double(step) * 0.3
  let readTime = listTime + 0.1
  _ = engine.apply(.deviceListChanged, at: listTime)
  let decision = engine.apply(settled(otherDefault()), at: readTime)
  if isRestore(decision) { restoreCount += 1 }
  if decision.didTripBreaker { tripped = true }
  if decision.isPaused { paused = true }
  check(
    "repeated system event \(step + 2) inside the echo window is ignored",
    isNone(decision),
    "t=\(readTime) (restore window still open until 3.1 s): \(actionName(decision))"
  )
}
check(
  "a burst inside the echo window must not trip the breaker",
  !tripped && !paused,
  "restores=\(restoreCount) tripped=\(tripped) paused=\(paused)"
)

// Scenario B: after the 2.0 s window expires a new attributed change restores.
var later = armedEngine()
_ = later.apply(.deviceListChanged, at: 1.0)
let firstLater = later.apply(settled(otherDefault()), at: 1.1)
check("setup B: first restore", isRestore(firstLater), actionName(firstLater))
_ = later.apply(.deviceListChanged, at: 3.0)
let afterWindow = later.apply(settled(otherDefault()), at: 3.2)
check(
  "after the 2.0 s echo window a new attributed change restores",
  isRestore(afterWindow) && !afterWindow.isPaused && !afterWindow.didTripBreaker,
  "t=3.2 (2.1 s after restore): \(actionName(afterWindow)) paused=\(afterWindow.isPaused) tripped=\(afterWindow.didTripBreaker)"
)

// Scenario C: a confirmed own reading ends the echo window.
var confirmed = armedEngine()
_ = confirmed.apply(.deviceListChanged, at: 1.0)
let firstConfirmed = confirmed.apply(settled(otherDefault()), at: 1.1)
check("setup C: first restore", isRestore(firstConfirmed), actionName(firstConfirmed))
let ownReading = confirmed.apply(settled(ours()), at: 1.2)
check("a confirmed own reading is none", isNone(ownReading), actionName(ownReading))
_ = confirmed.apply(.deviceListChanged, at: 1.5)
let afterOwnReading = confirmed.apply(settled(otherDefault()), at: 1.6)
check(
  "after a confirmed own reading the next attributed change restores",
  isRestore(afterOwnReading) && !afterOwnReading.didTripBreaker,
  "t=1.6: \(actionName(afterOwnReading)) tripped=\(afterOwnReading.didTripBreaker)"
)

print(failures == 0 ? "GUARD ECHO WINDOW: PASS" : "GUARD ECHO WINDOW: FAIL")
exit(failures == 0 ? 0 : 1)
''';
