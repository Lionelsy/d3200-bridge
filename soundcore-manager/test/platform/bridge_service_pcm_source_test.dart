// The bridge service as the single upstream consumer of the app's PCM
// listener state: while the listener is not bound no helper may run and the
// bind failure is published; once the listener binds again the service spawns
// the helper and follows its normal retry ladder.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_notify.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _connectedLine = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorLine =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const String _holdStopLog = '[Bridge] listener not bound; stopping helper';

/// Fake helper process: every line the service emits to stderr is driven by
/// the test, and kill signals are recorded.
class _FakeProcess implements Process {
  _FakeProcess({this.exitOnSigterm = true, this.exitOnSigkill = true}) {
    _stdin.stream.listen(
      stdinBytes.addAll,
      onDone: () {
        stdinClosed = true;
      },
    );
  }

  final bool exitOnSigterm;
  final bool exitOnSigkill;

  @override
  final int pid = 4242;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  final List<int> stdinBytes = <int>[];
  bool stdinClosed = false;
  late final IOSink _stdinSink = IOSink(_stdin.sink);

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

  bool get isFinished => _exitCode.isCompleted;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    if (signal == ProcessSignal.sigterm && exitOnSigterm) {
      finish(-15);
    } else if (signal == ProcessSignal.sigkill && exitOnSigkill) {
      finish(-9);
    }
    return true;
  }

  void line(String text) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode('$text\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) unawaited(_stderr.close());
    if (!_stdout.isClosed) unawaited(_stdout.close());
  }
}

/// One service instance with temp files, captured logs and a no-op grace
/// scheduler on the notifier so the tests never arm a real 60 s timer.
class _ServiceRig {
  _ServiceRig({
    List<_FakeProcess>? script,
    Future<_FakeProcess> Function()? launcher,
    bool useLogSink = true,
  }) {
    _script = script;
    _launcher = launcher;
    dir = Directory.systemTemp.createTempSync('pcm_source_service_');
    profileFile = File('${dir.path}/audio_profile.json');
    logFile = File('${dir.path}/soundcore-bridge.log');
    notifier = BridgeHealthNotifier(
      notify: alerts.add,
      schedule: (Duration duration, void Function() callback) {},
    );
    service = BridgeService.forTesting(
      launch: _launch,
      retryDelay: retryDelay,
      logSink: useLogSink ? logs.add : null,
      profileFile: profileFile,
      logFile: logFile,
      healthNotifier: notifier,
    );
  }

  static const Duration retryDelay = Duration(milliseconds: 30);
  late final List<_FakeProcess>? _script;
  late final Future<_FakeProcess> Function()? _launcher;
  late final Directory dir;
  late final File profileFile;
  late final File logFile;
  late final BridgeHealthNotifier notifier;
  late final BridgeService service;
  final List<_FakeProcess> processes = <_FakeProcess>[];
  final List<String> logs = <String>[];
  final List<BridgeHealth> alerts = <BridgeHealth>[];
  int _scriptIndex = 0;

  Future<Process> _launch() async {
    final custom = _launcher;
    if (custom != null) {
      final process = await custom();
      processes.add(process);
      return process;
    }
    final script = _script;
    final _FakeProcess process;
    if (script != null && _scriptIndex < script.length) {
      process = script[_scriptIndex++];
    } else {
      process = _FakeProcess();
    }
    processes.add(process);
    return process;
  }

  Future<void> dispose() async {
    await service.stop();
    notifier.dispose();
    for (final process in processes) {
      process.finish(0);
    }
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _after(Duration duration) => Future<void>.delayed(duration);

ValueNotifier<PcmTapState> _source(PcmTapState state) {
  final notifier = ValueNotifier<PcmTapState>(state);
  addTearDown(notifier.dispose);
  return notifier;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a service without an attached source keeps spawning and follows the helper', () async {
    final rig = _ServiceRig();
    addTearDown(rig.dispose);

    rig.service.start();
    await _until(
      () => rig.processes.length == 1,
      reason: 'the first helper spawn',
    );
    final first = rig.processes.first;
    first.line(_engineReady);
    first.line(_monitorLine);
    first.line(_connectedLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready without an attached source',
    );
    expect(rig.service.health.value.state, BridgeState.ready);
    expect(rig.service.health.value.engineAxis, BridgeAxisState.up);
    expect(rig.service.health.value.tcpAxis, BridgeAxisState.up);
    expect(rig.service.health.value.readbackAxis, BridgeAxisState.up);
    expect(rig.alerts, isEmpty);

    first.finish(0);
    await _until(
      () => rig.processes.length == 2,
      reason: 'the helper respawns after an exit',
    );
    expect(
      rig.service.health.value.state,
      BridgeState.starting,
      reason: 'a respawn restarts at the spawn boundary',
    );
  });

  test(
    'a binding listener withholds the helper and arms no retry timer',
    () async {
      final rig = _ServiceRig();
      addTearDown(rig.dispose);
      final source = _source(PcmTapState.binding);
      rig.service.attachPcmSource(source);

      rig.service.start();
      expect(rig.service.health.value, const BridgeHealth.starting());
      expect(rig.service.health.value.endToEndReady, isFalse);
      await _after(_ServiceRig.retryDelay * 3);
      expect(
        rig.processes,
        isEmpty,
        reason: 'no helper may spawn while the listener is binding',
      );
      expect(rig.alerts, isEmpty);
    },
  );

  test('a listening or skipped listener lets start spawn the helper and reach end-to-end ready', () async {
    for (final state in PcmTapState.values) {
      if (state != PcmTapState.listening && state != PcmTapState.skipped) {
        continue;
      }
      final rig = _ServiceRig();
      addTearDown(rig.dispose);
      final source = _source(state);
      rig.service.attachPcmSource(source);
      expect(
        rig.service.health.value,
        const BridgeHealth.starting(),
        reason: 'attaching before start publishes nothing ($state)',
      );

      rig.service.start();
      await _until(
        () => rig.processes.length == 1,
        reason: 'the helper spawns for a $state listener',
      );
      final helper = rig.processes.single;
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => rig.service.health.value.endToEndReady,
        reason: 'end-to-end ready for a $state listener',
      );
      expect(rig.service.health.value.engineAxis, BridgeAxisState.up);
      expect(rig.service.health.value.tcpAxis, BridgeAxisState.up);
      expect(rig.service.health.value.readbackAxis, BridgeAxisState.up);
    }
  });

  test('a failed listener attached before start publishes the bind failure synchronously', () async {
    final rig = _ServiceRig();
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.failed);
    rig.service.attachPcmSource(source);
    expect(
      rig.service.health.value,
      const BridgeHealth.starting(),
      reason: 'attaching before start publishes nothing',
    );
    expect(rig.alerts, isEmpty);

    rig.service.start();
    final health = rig.service.health.value;
    expect(health.state, BridgeState.failed);
    expect(health.failureKind, BridgeFailureKind.tcpBind);
    expect(health.endToEndReady, isFalse);
    expect(health.lastError, isNull);
    expect(rig.alerts, hasLength(1));
    expect(rig.alerts.single.state, BridgeState.failed);
    expect(rig.alerts.single.failureKind, BridgeFailureKind.tcpBind);
    await _after(_ServiceRig.retryDelay * 3);
    expect(
      rig.processes,
      isEmpty,
      reason: 'no helper may spawn while the listener is failed',
    );
  });

  test('helper lines during a listener hold are logged but leave the bind failure in place', () async {
    final rig = _ServiceRig(useLogSink: false);
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.failed);
    rig.service.attachPcmSource(source);
    rig.service.start();
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(rig.alerts, hasLength(1));

    rig.service.logStartup(_engineReady);
    rig.service.logStartup(_connectedLine);
    rig.service.logStartup(_monitorLine);
    rig.service.handleLogLineForTesting(
      'pcm2blackhole ready: soundcore Work id=7 out=48000Hz/2ch',
    );
    await rig.service.flushLog();
    final text = rig.logFile.readAsStringSync();
    expect(text, contains(_engineReady));
    expect(text, contains(_connectedLine));
    expect(text, contains(_monitorLine));

    expect(rig.service.health.value.state, BridgeState.failed);
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(rig.service.health.value.endToEndReady, isFalse);
    expect(rig.alerts, hasLength(1), reason: 'a held line must not re-alert');
    await _after(_ServiceRig.retryDelay * 3);
    expect(rig.processes, isEmpty);
  });

  test('an idle listener attached before start keeps health starting and launches nothing', () async {
    final rig = _ServiceRig();
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.idle);
    rig.service.attachPcmSource(source);

    rig.service.start();
    expect(rig.service.health.value, const BridgeHealth.starting());
    expect(rig.service.health.value.endToEndReady, isFalse);
    await _after(_ServiceRig.retryDelay * 3);
    expect(rig.processes, isEmpty);
    expect(rig.alerts, isEmpty);
  });

  test('attaching a ready listener to a running bridge leaves the ready health untouched', () async {
    final rig = _ServiceRig();
    addTearDown(rig.dispose);
    rig.service.start();
    await _until(() => rig.processes.length == 1, reason: 'the helper spawn');
    final helper = rig.processes.single;
    helper.line(_engineReady);
    helper.line(_connectedLine);
    helper.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready without an attached source',
    );
    final before = rig.service.health.value;

    final source = _source(PcmTapState.listening);
    rig.service.attachPcmSource(source);
    expect(rig.service.health.value, before);
    expect(rig.service.health.value.endToEndReady, isTrue);
    await _after(_ServiceRig.retryDelay * 3);
    expect(
      rig.processes,
      hasLength(1),
      reason: 'attaching a ready listener must not spawn another helper',
    );
    expect(helper.kills, isEmpty);
  });

  test('replacing a ready listener with a failed state stops the helper and publishes the bind failure', () async {
    final first = _FakeProcess(exitOnSigterm: false, exitOnSigkill: false);
    final rig = _ServiceRig(script: [first]);
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.listening);
    rig.service.attachPcmSource(source);
    rig.service.start();
    await _until(() => rig.processes.length == 1, reason: 'the helper spawn');
    first.line(_engineReady);
    first.line(_connectedLine);
    first.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready before the hold',
    );
    expect(rig.alerts, isEmpty);

    source.value = PcmTapState.failed;
    final health = rig.service.health.value;
    expect(health.state, BridgeState.failed);
    expect(health.failureKind, BridgeFailureKind.tcpBind);
    expect(health.endToEndReady, isFalse);
    expect(rig.alerts, hasLength(1));
    expect(rig.alerts.single.failureKind, BridgeFailureKind.tcpBind);
    expect(
      first.kills.where((signal) => signal == ProcessSignal.sigterm),
      hasLength(1),
      reason: 'the running helper is stopped once',
    );
    expect(rig.logs, contains(_holdStopLog));

    // Lines still draining from the stopped helper are logged but ignored.
    const lateLine =
        'pcm2blackhole ready: soundcore Work id=77 out=48000Hz/2ch';
    first.line(lateLine);
    await _until(
      () => rig.logs.contains(lateLine),
      reason: 'a held helper line is still logged',
    );
    expect(rig.service.health.value.state, BridgeState.failed);
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    first.finish(-15);

    await _after(_ServiceRig.retryDelay * 3);
    expect(
      rig.processes,
      hasLength(1),
      reason: 'no helper may respawn during the hold',
    );
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(rig.alerts, hasLength(1));
  });

  test('a listener that turns ready again publishes starting, spawns a new helper and resumes the retry ladder', () async {
    final first = _FakeProcess(exitOnSigterm: false, exitOnSigkill: false);
    final rig = _ServiceRig(script: [first, _FakeProcess(), _FakeProcess()]);
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.listening);
    rig.service.attachPcmSource(source);
    rig.service.start();
    await _until(
      () => rig.processes.length == 1,
      reason: 'the first helper spawn',
    );
    first.line(_engineReady);
    first.line(_connectedLine);
    first.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready before the hold',
    );

    source.value = PcmTapState.failed;
    expect(rig.service.health.value.state, BridgeState.failed);
    first.finish(-15);

    source.value = PcmTapState.listening;
    expect(
      rig.service.health.value.state,
      BridgeState.starting,
      reason: 'recovery restarts at the spawn boundary synchronously',
    );
    await _until(
      () => rig.processes.length == 2,
      reason: 'a second helper spawns after recovery',
    );
    final second = rig.processes[1];
    second.line(_engineReady);
    second.line(_connectedLine);
    second.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready again',
    );

    second.finish(1);
    await _until(
      () => rig.processes.length == 3,
      reason: 'the helper retry ladder is active again',
    );
  });

  test(
    'stopping while the listener is held prevents any later launch',
    () async {
      final rig = _ServiceRig();
      addTearDown(rig.dispose);
      final source = _source(PcmTapState.failed);
      rig.service.attachPcmSource(source);
      rig.service.start();
      expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);

      await rig.service.stop();
      source.value = PcmTapState.listening;
      final other = _source(PcmTapState.listening);
      rig.service.attachPcmSource(other);
      rig.service.start();
      await _after(_ServiceRig.retryDelay * 3);
      expect(
        rig.processes,
        isEmpty,
        reason: 'a stopped service must never launch after the hold ends',
      );
      expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    },
  );

  test(
    'listener transitions after stop leave the last published health untouched',
    () async {
      final rig = _ServiceRig();
      addTearDown(rig.dispose);
      final source = _source(PcmTapState.listening);
      rig.service.attachPcmSource(source);
      rig.service.start();
      await _until(() => rig.processes.length == 1, reason: 'the helper spawn');
      final helper = rig.processes.single;
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => rig.service.health.value.endToEndReady,
        reason: 'end-to-end ready before stop',
      );
      final beforeStop = rig.service.health.value;

      await rig.service.stop();
      expect(rig.service.health.value, beforeStop);
      source.value = PcmTapState.failed;
      source.value = PcmTapState.listening;
      await _after(_ServiceRig.retryDelay * 3);
      expect(rig.service.health.value, beforeStop);
      expect(
        rig.processes,
        hasLength(1),
        reason: 'late listener changes after stop must not spawn',
      );
    },
  );

  test('a stale process exit does not clear the replacement helper', () async {
    final first = _FakeProcess(exitOnSigterm: false, exitOnSigkill: false);
    final replacement = _FakeProcess();
    final rig = _ServiceRig(script: [first, replacement]);
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.listening);
    rig.service.attachPcmSource(source);
    rig.service.start();
    await _until(
      () => rig.processes.length == 1,
      reason: 'the first helper spawn',
    );
    first.line(_engineReady);
    first.line(_connectedLine);
    first.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready before the hold',
    );

    source.value = PcmTapState.failed;
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(first.kills, contains(ProcessSignal.sigterm));

    source.value = PcmTapState.listening;
    await _until(
      () => rig.processes.length == 2,
      reason: 'the replacement helper spawn',
    );
    replacement.line(_engineReady);
    replacement.line(_connectedLine);
    replacement.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'ready through the replacement helper',
    );

    // The old process dies only now, after its replacement is running.
    first.finish(-15);
    await _after(_ServiceRig.retryDelay * 3);
    expect(
      rig.service.health.value.endToEndReady,
      isTrue,
      reason: 'a stale exit must not publish a failure for the new helper',
    );
    expect(
      rig.processes,
      hasLength(2),
      reason: 'a stale exit must not schedule a respawn',
    );
    await rig.service.stop();
    expect(
      replacement.kills.where((signal) => signal == ProcessSignal.sigterm),
      hasLength(1),
      reason: 'the replacement helper is still the supervised process',
    );
  });

  test('a spawn that resolves after the listener is held is killed and never supervised', () async {
    final gate = Completer<_FakeProcess>();
    final spawned = _FakeProcess();
    var launchCalls = 0;
    final rig = _ServiceRig(
      launcher: () {
        launchCalls++;
        return gate.future;
      },
    );
    addTearDown(rig.dispose);
    final source = _source(PcmTapState.listening);
    rig.service.attachPcmSource(source);
    rig.service.start();
    await _until(() => launchCalls == 1, reason: 'the launcher is reached');
    source.value = PcmTapState.failed;
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(spawned.kills, isEmpty);

    gate.complete(spawned);
    await _until(
      () => spawned.kills.contains(ProcessSignal.sigterm),
      reason: 'the late helper is killed on resolve',
    );
    await _until(
      () => rig.logs.contains(_holdStopLog),
      reason: 'the late helper kill is logged',
    );
    spawned.finish(-15);
    await _after(_ServiceRig.retryDelay * 3);
    expect(
      launchCalls,
      1,
      reason: 'no respawn after the late helper was killed',
    );
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(rig.processes, hasLength(1));

    await rig.service.stop();
    expect(
      spawned.kills.where((signal) => signal == ProcessSignal.sigterm),
      hasLength(1),
      reason:
          'the killed late helper was never adopted as the supervised process',
    );
    expect(rig.logs, contains('[Bridge] stop: idle'));
  });

  test('attaching a new listener source detaches the previous one', () async {
    final rig = _ServiceRig();
    addTearDown(rig.dispose);
    final first = _source(PcmTapState.failed);
    final second = _source(PcmTapState.idle);
    rig.service.attachPcmSource(first);
    rig.service.start();
    expect(rig.service.health.value.failureKind, BridgeFailureKind.tcpBind);
    expect(rig.alerts, hasLength(1));

    rig.service.attachPcmSource(second);
    expect(
      rig.service.health.value,
      const BridgeHealth.starting(),
      reason: 'replacing the source evaluates the new state immediately',
    );
    first.value = PcmTapState.listening;
    await _after(_ServiceRig.retryDelay * 3);
    expect(
      rig.processes,
      isEmpty,
      reason: 'the detached source must not drive the service',
    );
    expect(rig.service.health.value, const BridgeHealth.starting());

    second.value = PcmTapState.listening;
    await _until(
      () => rig.processes.length == 1,
      reason: 'the active source drives the service',
    );
    final helper = rig.processes.single;
    helper.line(_engineReady);
    helper.line(_connectedLine);
    helper.line(_monitorLine);
    await _until(
      () => rig.service.health.value.endToEndReady,
      reason: 'end-to-end ready through the replacement source',
    );
  });
}
