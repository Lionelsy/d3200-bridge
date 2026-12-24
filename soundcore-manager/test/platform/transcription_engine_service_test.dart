// Offline tests for the local transcription engine supervisor.
//
// Every test uses a fake Process implementation and a fake
// ModelTransferPlatform: no helper binary is started, no socket is opened and
// no network access happens. The supervisor argv contract is pinned to
// `--port 0` + `--parent-pid` and a fresh random token per spawn.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:flutter_test/flutter_test.dart';

// ── Fakes ──────────────────────────────────────────────────────────────

class _FakeProcess implements Process {
  _FakeProcess({this.exitOnSigterm = true, this.exitOnSigkill = true}) {
    _stdin.stream.listen(stdinBytes.addAll, onDone: _stdinDone);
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
  void _stdinDone() {
    stdinClosed = true;
  }

  String get stdinText => utf8.decode(stdinBytes, allowMalformed: true);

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

  void emit(String line) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode('$line\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) _stderr.close();
    if (!_stdout.isClosed) _stdout.close();
  }
}

class _FakePlatform implements ModelTransferPlatform {
  final List<String> beginReasons = <String>[];
  final List<int> begunIds = <int>[];
  final List<int> endedIds = <int>[];
  int beginCalls = 0;
  int nextId = 100;
  Object? beginError;
  Object? endError;
  Completer<void>? beginGate;

  @override
  Future<int> beginActivity(String reason) async {
    beginCalls++;
    beginReasons.add(reason);
    final gate = beginGate;
    if (gate != null) await gate.future;
    final error = beginError;
    if (error != null) throw error;
    final id = nextId++;
    begunIds.add(id);
    return id;
  }

  @override
  Future<void> endActivity(int id) async {
    endedIds.add(id);
    final error = endError;
    if (error != null) throw error;
  }

  @override
  Future<int> availableDiskBytes(String path) async =>
      throw UnimplementedError();

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      throw UnimplementedError();
}

class _Rig {
  _Rig({
    Duration retryBase = const Duration(milliseconds: 5),
    Duration readyTimeout = const Duration(seconds: 2),
    Duration stableRun = const Duration(seconds: 10),
    Duration restartWindow = const Duration(minutes: 10),
    int maxRestartAttempts = 5,
    DateTime Function()? now,
    String Function()? tokenFactory,
    String? helperPath,
    String? modelRootOverride,
    _FakePlatform? platform,
    Future<Process> Function(List<String> args)? customLauncher,
    Duration Function(int seconds)? idleReclaimDelay,
    this.withLauncher = true,
    this.exitOnSigterm = true,
    this.exitOnSigkill = true,
  }) : platform = platform ?? _FakePlatform() {
    service = TranscriptionEngineService.forTesting(
      launcher: withLauncher
          ? (args) async {
              launches.add(List<String>.of(args));
              final custom = customLauncher;
              if (custom != null) return custom(args);
              final process = _FakeProcess(
                exitOnSigterm: exitOnSigterm,
                exitOnSigkill: exitOnSigkill,
              );
              processes.add(process);
              return process;
            }
          : null,
      helperPath: helperPath,
      modelRootOverride: modelRootOverride,
      platform: this.platform,
      retryBase: retryBase,
      readyTimeout: readyTimeout,
      stableRun: stableRun,
      restartWindow: restartWindow,
      maxRestartAttempts: maxRestartAttempts,
      logSink: logs.add,
      now: now,
      tokenFactory: tokenFactory,
      idleReclaimDelay: idleReclaimDelay,
    );
    addTearDown(_dispose);
  }

  final _FakePlatform platform;
  final List<List<String>> launches = <List<String>>[];
  final List<_FakeProcess> processes = <_FakeProcess>[];
  final List<String> logs = <String>[];
  final bool withLauncher;
  final bool exitOnSigterm;
  final bool exitOnSigkill;
  late final TranscriptionEngineService service;

  Future<void> _dispose() async {
    await service.dispose();
    for (final process in processes) {
      process.finish(-15);
    }
  }
}

// ── Helpers ────────────────────────────────────────────────────────────

String _argValue(List<String> args, String flag) {
  final index = args.indexOf(flag);
  expect(index, isNonNegative, reason: 'missing $flag in $args');
  expect(index + 1, lessThan(args.length), reason: 'missing value for $flag');
  return args[index + 1];
}

void _emitReady(_FakeProcess process, int port) {
  process.emit('pcm2text starting');
  process.emit('pcm2text model-loading');
  process.emit('pcm2text ready {"port":$port}');
}

Future<void> _settle([int rounds = 8]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  String? description,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${description ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

Future<_FakeProcess> _waitForProcess(
  List<_FakeProcess> processes,
  int index,
) async {
  await _waitUntil(
    () => processes.length > index,
    description: 'process #$index launch',
  );
  return processes[index];
}

Future<String> _waitForStdinToken(_FakeProcess process) async {
  await _waitUntil(
    () => process.stdinClosed && process.stdinText.endsWith('\n'),
    description: 'token written to stdin and closed',
  );
  return process.stdinText.trim();
}

Matcher _isEngineException({
  required String reason,
  String? key,
  String? nextStep,
}) {
  var matcher = isA<TranscriptionEngineException>().having(
    (e) => e.reason,
    'reason',
    reason,
  );
  if (key != null) {
    matcher = matcher.having((e) => e.key, 'key', key);
  }
  if (nextStep != null) {
    matcher = matcher.having((e) => e.nextStep, 'nextStep', nextStep);
  }
  return throwsA(matcher);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('argv, ready parsing and endpoint', () {
    test('parses ready port, injects endpoint and pins the argv contract', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        language: 'zh',
        idleTimeoutSeconds: 90,
      );
      final process = await _waitForProcess(rig.processes, 0);
      expect(rig.launches, hasLength(1));
      final args = rig.launches.single;
      final token = await _waitForStdinToken(process);
      expect(token, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(process.stdinText, '$token\n');
      expect(process.stdinClosed, isTrue);
      expect(args, <String>[
        '--parent-pid',
        '$pid',
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--token-stdin',
        '--model',
        '/tmp/models/qwen3-asr-0.6b-8bit/model',
        '--language',
        'zh',
        '--idle-timeout',
        '90',
      ]);
      expect(args, isNot(contains('--threads')));
      expect(args, isNot(contains('--lib-dir')));
      expect(args, isNot(contains('--context')));
      expect(args, isNot(contains('--max-seconds')));
      expect(args, isNot(contains('--token')));
      expect(args.any((arg) => arg.contains(token)), isFalse);
      expect(
        rig.service.health.value,
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.starting,
        ),
      );

      process.emit('pcm2text starting');
      process.emit('pcm2text model-loading');
      process.emit('pcm2text ready {"port":"not-a-port"}');
      await _settle();
      expect(
        rig.service.health.value.state,
        isNot(TranscriptionEngineState.ready),
      );

      process.emit('pcm2text ready {"port":51234}');
      final endpoint = await future;
      await _waitUntil(
        () => rig.platform.begunIds.isNotEmpty,
        description: 'beginActivity after ready',
      );
      expect(endpoint.baseUrl, Uri.parse('http://127.0.0.1:51234'));
      expect(endpoint.baseUrl.port, 51234);
      expect(endpoint.baseUrl.host, '127.0.0.1');
      expect(endpoint.token, token);
      expect(endpoint.toString(), isNot(contains(token)));
      expect(endpoint.headers['X-D3200-Token'], token);
      expect(
        rig.service.health.value,
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.ready,
          port: 51234,
        ),
      );
      expect(rig.platform.beginReasons, <String>['Local transcription']);

      // Duplicate ready lines must not re-begin the activity or move the port.
      process.emit('pcm2text ready {"port":55555}');
      process.emit('pcm2text inference {"ms":12}');
      await _settle();
      expect(rig.platform.beginCalls, 1);
      expect(rig.service.health.value.port, 51234);

      final reused = await rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        language: 'zh',
        idleTimeoutSeconds: 90,
      );
      expect(reused, endpoint);
      expect(rig.launches, hasLength(1));
      await rig.service.stop();
    });

    test(
      'concurrent ensureReady calls share one startup and one endpoint',
      () async {
        final rig = _Rig();
        final a = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final b = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        expect(rig.launches, hasLength(1));
        _emitReady(process, 43001);
        final first = await a;
        final second = await b;
        expect(identical(first, second), isTrue);
        expect(first.baseUrl.port, 43001);
        expect(rig.launches, hasLength(1));

        final third = await rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        expect(third, first);
        expect(rig.launches, hasLength(1));
        await rig.service.stop();
      },
    );

    test('each spawn generates a fresh 256-bit random token', () async {
      final rig = _Rig();
      final tokens = <String>[];
      for (var i = 0; i < 3; i++) {
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, i);
        tokens.add(await _waitForStdinToken(process));
        expect(rig.launches[i], contains('--token-stdin'));
        expect(rig.launches[i], isNot(contains('--token')));
        _emitReady(process, 44000 + i);
        await future;
        await rig.service.stop();
      }
      expect(tokens.toSet(), hasLength(3));
      for (final token in tokens) {
        expect(token, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
    });

    test('empty language normalizes to auto and modelRootOverride resolves relative paths', () async {
      final rig = _Rig(modelRootOverride: '/tmp/model-root');
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: 'models/qwen3-asr-0.6b-8bit/model',
        language: '  ',
      );
      final process = await _waitForProcess(rig.processes, 0);
      final args = rig.launches.single;
      expect(_argValue(args, '--language'), 'auto');
      expect(
        _argValue(args, '--model'),
        '/tmp/model-root/models/qwen3-asr-0.6b-8bit/model',
      );
      _emitReady(process, 46000);
      final endpoint = await future;
      expect(endpoint.baseUrl.port, 46000);
      await rig.service.stop();
    });

    test(
      'keep-ready restarts an already-ready idle-mode helper with idle=0',
      () async {
        final rig = _Rig();
        final firstFuture = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        expect(_argValue(rig.launches.single, '--idle-timeout'), '120');
        _emitReady(p1, 46101);
        final first = await firstFuture;

        rig.service.setKeepReadyDuringRecording(true);
        final secondFuture = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(p1.kills, contains(ProcessSignal.sigterm));
        expect(rig.launches, hasLength(2));
        expect(_argValue(rig.launches[1], '--idle-timeout'), '0');
        _emitReady(p2, 46102);
        final second = await secondFuture;
        expect(second.baseUrl.port, 46102);
        expect(second.token, isNot(first.token));
        expect(
          rig.service.health.value,
          const TranscriptionEngineHealth(
            state: TranscriptionEngineState.ready,
            port: 46102,
          ),
        );
        await rig.service.stop();
      },
    );

    test('releasing keep-ready reclaims an idle=0 helper after the configured timeout', () async {
      final rig = _Rig();
      rig.service.setKeepReadyDuringRecording(true);
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        idleTimeoutSeconds: 1,
      );
      final process = await _waitForProcess(rig.processes, 0);
      expect(rig.launches, hasLength(1));
      expect(_argValue(rig.launches.single, '--idle-timeout'), '0');
      _emitReady(process, 46110);
      await future;

      rig.service.setKeepReadyDuringRecording(false);
      await _settle();
      expect(
        rig.service.health.value.state,
        TranscriptionEngineState.ready,
        reason: 'the warm helper stays available until the idle timeout',
      );
      expect(rig.launches, hasLength(1));
      await _waitUntil(
        () =>
            rig.service.health.value.state == TranscriptionEngineState.stopped,
        description: 'idle reclaim stopped the helper',
        timeout: const Duration(seconds: 3),
      );
      expect(process.kills, contains(ProcessSignal.sigterm));
    });

    test(
      'hot reuse cancels and reschedules the keep-ready release timer',
      () async {
        final rig = _Rig(
          idleReclaimDelay: (_) => const Duration(milliseconds: 800),
        );
        rig.service.setKeepReadyDuringRecording(true);
        final firstFuture = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        expect(_argValue(rig.launches.single, '--idle-timeout'), '0');
        _emitReady(p1, 46201);
        final endpoint = await firstFuture;

        rig.service.setKeepReadyDuringRecording(false);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(rig.service.health.value.state, TranscriptionEngineState.ready);

        final reused = await rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        expect(reused, endpoint);
        expect(rig.launches, hasLength(1));

        // Past the original release deadline the helper must still be alive
        // because the hot reuse rescheduled the timer.
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(rig.service.health.value.state, TranscriptionEngineState.ready);
        expect(p1.kills, isEmpty);

        await _waitUntil(
          () =>
              rig.service.health.value.state ==
              TranscriptionEngineState.stopped,
          description: 'rescheduled idle reclaim stopped the helper',
          timeout: const Duration(seconds: 3),
        );
        expect(p1.kills, contains(ProcessSignal.sigterm));
        await rig.service.stop();
      },
    );

    test('enabling keep-ready does not SIGTERM a helper while a request is in flight', () async {
      final rig = _Rig();
      final firstFuture = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        idleTimeoutSeconds: 120,
      );
      final p1 = await _waitForProcess(rig.processes, 0);
      _emitReady(p1, 46301);
      await firstFuture;
      expect(rig.service.inFlightRequests, 0);

      rig.service.beginRequest();
      expect(rig.service.inFlightRequests, 1);
      rig.service.setKeepReadyDuringRecording(true);
      await _settle();
      expect(p1.kills, isEmpty);
      expect(rig.launches, hasLength(1));
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);

      rig.service.endRequest();
      expect(rig.service.inFlightRequests, 0);
      final p2 = await _waitForProcess(rig.processes, 1);
      expect(p1.kills, contains(ProcessSignal.sigterm));
      expect(_argValue(rig.launches[1], '--idle-timeout'), '0');
      _emitReady(p2, 46302);
      final restarted = await rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        idleTimeoutSeconds: 120,
      );
      expect(restarted.baseUrl.port, 46302);
      expect(rig.launches, hasLength(2));
      await rig.service.stop();
    });

    test(
      'an in-flight request cancels idle reclaim until completion',
      () async {
        final rig = _Rig(
          idleReclaimDelay: (_) => const Duration(milliseconds: 250),
        );
        rig.service.setKeepReadyDuringRecording(true);
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final process = await _waitForProcess(rig.processes, 0);
        _emitReady(process, 46401);
        await future;

        rig.service.setKeepReadyDuringRecording(false);
        rig.service.beginRequest();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(rig.service.health.value.state, TranscriptionEngineState.ready);
        expect(process.kills, isEmpty);

        rig.service.endRequest();
        await _waitUntil(
          () =>
              rig.service.health.value.state ==
              TranscriptionEngineState.stopped,
          description: 'idle reclaim after last request',
          timeout: const Duration(seconds: 3),
        );
        expect(process.kills, contains(ProcessSignal.sigterm));
      },
    );

    test(
      'setKeepReadyDuringRecording uses idle-timeout 0 for new spawns',
      () async {
        final rig = _Rig();
        rig.service.setKeepReadyDuringRecording(true);
        expect(rig.service.keepReadyDuringRecording, isTrue);
        final first = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        expect(_argValue(rig.launches.single, '--idle-timeout'), '0');
        _emitReady(p1, 46010);
        await first;
        await rig.service.stop();

        rig.service.setKeepReadyDuringRecording(false);
        final second = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: 120,
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(_argValue(rig.launches[1], '--idle-timeout'), '120');
        _emitReady(p2, 46011);
        await second;
        await rig.service.stop();
      },
    );
  });

  group('mlx engine contract (directory model, context, markers)', () {
    test(
      'buildTranscriptionEngineArgs pins the MLX argv and drops removed flags',
      () {
        final base = buildTranscriptionEngineArgs(
          parentPid: 77,
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'auto',
          idleTimeoutSeconds: 120,
          token: 'secret-token-value',
        );
        expect(base, <String>[
          '--parent-pid',
          '77',
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--token-stdin',
          '--model',
          '/tmp/models/qwen3-asr-0.6b-8bit/model',
          '--language',
          'auto',
          '--idle-timeout',
          '120',
        ]);
        expect(base, isNot(contains('--threads')));
        expect(base, isNot(contains('--lib-dir')));
        expect(base, isNot(contains('--context')));
        expect(base, isNot(contains('--max-seconds')));
        expect(base, isNot(contains('secret-token-value')));
        expect(base, isNot(contains('--token')));

        final withOptions = buildTranscriptionEngineArgs(
          parentPid: 77,
          modelPath: '/tmp/models/Qwen3 ASR 0.6B/model',
          language: 'Chinese',
          idleTimeoutSeconds: 0,
          maxSeconds: 0,
        );
        expect(withOptions, <String>[
          '--parent-pid',
          '77',
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--token-stdin',
          '--model',
          '/tmp/models/Qwen3 ASR 0.6B/model',
          '--language',
          'Chinese',
          '--idle-timeout',
          '0',
          '--max-seconds',
          '0',
        ]);
        expect(withOptions, isNot(contains('--context')));
        expect(withOptions, isNot(contains('--threads')));
        expect(withOptions, isNot(contains('--lib-dir')));

        final noMaxSeconds = buildTranscriptionEngineArgs(
          parentPid: 7,
          modelPath: '/tmp/models/m/model',
          language: 'auto',
          idleTimeoutSeconds: 30,
        );
        expect(noMaxSeconds, isNot(contains('--context')));
        expect(noMaxSeconds, isNot(contains('--max-seconds')));
      },
    );

    test('--model receives the verified model directory verbatim', () async {
      final rig = _Rig();
      const modelDir = '/tmp/models/Qwen3 ASR 0.6B/model';
      final future = rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: modelDir,
        language: 'zh',
      );
      final process = await _waitForProcess(rig.processes, 0);
      final args = rig.launches.single;
      expect(_argValue(args, '--model'), modelDir);
      expect(args.where((arg) => arg == modelDir), hasLength(1));
      expect(args, isNot(contains('--threads')));
      expect(args, isNot(contains('--lib-dir')));
      _emitReady(process, 46500);
      final endpoint = await future;
      expect(endpoint.baseUrl.port, 46500);
      await rig.service.stop();
    });

    test(
      'max-seconds is appended when supplied; context never enters argv',
      () async {
        final rig = _Rig();
        final future = rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh',
          context: '  Project X 术语  ',
          maxSeconds: 240,
        );
        final process = await _waitForProcess(rig.processes, 0);
        final args = rig.launches.single;
        expect(args, isNot(contains('--context')));
        expect(args, isNot(contains('Project X 术语')));
        expect(_argValue(args, '--max-seconds'), '240');
        expect(args.where((arg) => arg == '--max-seconds'), hasLength(1));
        expect(rig.logs.join('\n'), isNot(contains('context=')));
        expect(rig.logs.join('\n'), isNot(contains('Project X 术语')));
        expect(rig.logs.join('\n'), contains('max-seconds=240'));
        _emitReady(process, 46601);
        final endpoint = await future;
        expect(endpoint.baseUrl.port, 46601);

        // Same launch parameters reuse the helper regardless of context edits.
        final reused = await rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh',
          context: 'Different hotwords',
          maxSeconds: 240,
        );
        expect(reused, endpoint);
        expect(rig.launches, hasLength(1));

        // max-seconds 0 is forwarded verbatim.
        final next = rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh',
          context: '   ',
          maxSeconds: 0,
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(process.kills, contains(ProcessSignal.sigterm));
        expect(rig.launches, hasLength(2));
        final args2 = rig.launches[1];
        expect(args2, isNot(contains('--context')));
        expect(_argValue(args2, '--max-seconds'), '0');
        expect(rig.logs.join('\n'), contains('max-seconds=0'));
        _emitReady(p2, 46602);
        final endpoint2 = await next;
        expect(endpoint2.baseUrl.port, 46602);
        await rig.service.stop();
      },
    );

    test(
      'changing context reuses the helper; changing max-seconds restarts',
      () async {
        final rig = _Rig();
        final first = rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: '旧热词',
          maxSeconds: 60,
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        expect(rig.launches.single, isNot(contains('--context')));
        expect(_argValue(rig.launches.single, '--max-seconds'), '60');
        _emitReady(p1, 43101);
        final firstEndpoint = await first;

        final second = await rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: '新热词',
          maxSeconds: 60,
        );
        expect(second, firstEndpoint);
        expect(rig.launches, hasLength(1));
        expect(p1.kills, isEmpty);

        final third = rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: '新热词',
          maxSeconds: 120,
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(p1.kills, contains(ProcessSignal.sigterm));
        expect(_argValue(rig.launches[1], '--max-seconds'), '120');
        _emitReady(p2, 43102);
        await third;
        expect(rig.launches, hasLength(2));
        await rig.service.stop();
      },
    );

    test(
      'switching the model directory restarts the helper with the new --model',
      () async {
        final rig = _Rig();
        final first = rig.service.ensureReady(
          modelId: 'qwen3-asr-0.6b-8bit',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        _emitReady(p1, 42401);
        final e1 = await first;

        final second = rig.service.ensureReady(
          modelId: 'whisper-large-v3-turbo-asr-8bit',
          modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(p1.kills, <ProcessSignal>[ProcessSignal.sigterm]);
        expect(p1.isFinished, isTrue);
        expect(
          _argValue(rig.launches[1], '--model'),
          '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
        );
        expect(_argValue(rig.launches[1], '--language'), 'auto');
        expect(rig.launches[1], isNot(contains('--context')));
        expect(rig.launches[1], isNot(contains('--threads')));
        _emitReady(p2, 42402);
        final e2 = await second;
        expect(e2.baseUrl.port, 42402);
        expect(e2.token, isNot(e1.token));
        expect(rig.launches, hasLength(2));
        await rig.service.stop();
      },
    );

    test('model-loaded reports family, quant, mlx source and context support', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        language: 'zh',
      );
      final process = await _waitForProcess(rig.processes, 0);
      process.emit('pcm2text starting');
      process.emit('pcm2text model-loading');
      process.emit(
        'pcm2text model-loaded {"load_ms":245,"family":"qwen3_asr","quant":"8bit","source":"mlx","context":true}',
      );
      await _settle();
      expect(rig.service.health.value.state, TranscriptionEngineState.starting);
      expect(
        rig.service.health.value.model,
        const TranscriptionEngineModelInfo(
          loadMs: 245,
          family: 'qwen3_asr',
          quant: '8bit',
          source: 'mlx',
          contextSupported: true,
        ),
      );
      expect(rig.service.health.value.modelFamily, 'qwen3_asr');
      expect(rig.service.health.value.modelQuant, '8bit');
      expect(rig.service.health.value.modelSource, 'mlx');
      expect(rig.service.health.value.modelLoadMs, 245);
      expect(rig.service.health.value.modelSupportsContext, isTrue);

      process.emit('pcm2text ready {"port":51235}');
      final endpoint = await future;
      expect(endpoint.baseUrl.port, 51235);
      expect(
        rig.service.health.value,
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.ready,
          port: 51235,
          model: TranscriptionEngineModelInfo(
            loadMs: 245,
            family: 'qwen3_asr',
            quant: '8bit',
            source: 'mlx',
            contextSupported: true,
          ),
        ),
      );

      // A later model-loaded refresh updates metadata without losing the port.
      process.emit(
        'pcm2text model-loaded {"load_ms":12,"family":"whisper","quant":"8bit","source":"mlx","context":false}',
      );
      await _settle();
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);
      expect(rig.service.health.value.port, 51235);
      expect(rig.service.health.value.modelFamily, 'whisper');
      expect(rig.service.health.value.modelSupportsContext, isFalse);
      await rig.service.stop();
    });

    test(
      'model-loaded tolerates legacy payload keys and ignores malformed lines',
      () async {
        final rig = _Rig();
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/m1/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        process.emit('pcm2text starting');
        process.emit('pcm2text model-loaded not-json');
        await _settle();
        expect(rig.service.health.value.model, isNull);
        expect(rig.logs.join('\n'), contains('ignored malformed model-loaded'));
        process.emit(
          'pcm2text model-loaded {"ms":321,"backend":"whisper","caps_ok":true}',
        );
        await _settle();
        expect(
          rig.service.health.value.model,
          const TranscriptionEngineModelInfo(
            loadMs: 321,
            family: 'whisper',
            quant: '',
            source: 'mlx',
            contextSupported: true,
          ),
        );
        process.emit('pcm2text ready {"port":51236}');
        final endpoint = await future;
        expect(endpoint.baseUrl.port, 51236);
        expect(rig.service.health.value.modelFamily, 'whisper');
        expect(rig.service.health.value.modelSupportsContext, isTrue);
        await rig.service.stop();
      },
    );

    test('read-only stderr markers are logged without changing health or restarting', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      final token = await _waitForStdinToken(process);
      process.emit('pcm2text starting');
      process.emit('pcm2text listening {"host":"127.0.0.1","port":51237}');
      process.emit('pcm2text model-loading');
      process.emit(
        'pcm2text model-loaded {"load_ms":10,"family":"qwen3_asr","quant":"8bit","source":"mlx","context":true}',
      );
      await _settle();
      expect(rig.service.health.value.state, TranscriptionEngineState.starting);
      process.emit('pcm2text ready {"port":51237}');
      final endpoint = await future;
      expect(endpoint.token, token);
      process.emit('pcm2text inference {"ms":12}');
      process.emit(
        'pcm2text inference-error {"code":"invalid-language","status":400}',
      );
      process.emit('pcm2text vad {"speech":true}');
      process.emit('pcm2text parent-exit');
      process.emit('pcm2text signal-exit {"signal":15}');
      await _settle();
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);
      expect(rig.service.health.value.port, 51237);
      expect(rig.launches, hasLength(1));
      expect(process.kills, isEmpty);
      final joined = rig.logs.join('\n');
      expect(joined, contains('pcm2text listening'));
      expect(joined, contains('pcm2text model-loading'));
      expect(joined, contains('pcm2text inference '));
      expect(joined, contains('pcm2text inference-error'));
      expect(joined, contains('pcm2text vad'));
      expect(joined, contains('pcm2text parent-exit'));
      expect(joined, contains('pcm2text signal-exit'));
      await rig.service.stop();
    });

    test(
      'unsupported-model-type failure exhausts the restart budget',
      () async {
        final rig = _Rig(
          retryBase: const Duration(milliseconds: 2),
          maxRestartAttempts: 1,
        );
        final future = rig.service.ensureReady(
          modelId: 'unsupported-model',
          modelPath: '/tmp/models/unknown/model',
        );
        for (var i = 0; i < 2; i++) {
          final process = await _waitForProcess(rig.processes, i);
          await _waitForStdinToken(process);
          process.emit('pcm2text starting');
          process.emit('pcm2text model-loading');
          process.emit('pcm2text failed {"reason":"unsupported-model-type"}');
          process.finish(1);
          await _settle();
        }
        await expectLater(
          future,
          _isEngineException(
            reason: TranscriptionEngineReasons.unsupportedModelType,
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.retryLater,
          ),
        );
        expect(
          TranscriptionEngineReasons.unsupportedModelType,
          'unsupported-model-type',
        );
        expect(rig.launches, hasLength(2));
        expect(
          rig.launches.every(
            (args) =>
                !args.contains('--threads') && !args.contains('--lib-dir'),
          ),
          isTrue,
        );
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(rig.service.health.value.reason, 'unsupported-model-type');
        expect(
          rig.service.health.value.nextStep,
          TranscriptionEngineNextSteps.retryLater,
        );
        expect(rig.platform.begunIds, isEmpty);
        await rig.service.stop();
      },
    );

    test('warmup-failed failure surfaces as a start failure', () async {
      final rig = _Rig(
        retryBase: const Duration(milliseconds: 2),
        maxRestartAttempts: 1,
      );
      final future = rig.service.ensureReady(
        modelId: 'qwen3-asr-0.6b-8bit',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      for (var i = 0; i < 2; i++) {
        final process = await _waitForProcess(rig.processes, i);
        process.emit('pcm2text starting');
        process.emit('pcm2text failed {"reason":"warmup-failed"}');
        process.finish(1);
        await _settle();
      }
      await expectLater(
        future,
        _isEngineException(
          reason: TranscriptionEngineReasons.warmupFailed,
          key: TranscriptionEngineErrorKeys.startFailed,
          nextStep: TranscriptionEngineNextSteps.retryLater,
        ),
      );
      expect(TranscriptionEngineReasons.warmupFailed, 'warmup-failed');
      expect(rig.service.health.value.state, TranscriptionEngineState.failed);
      expect(rig.service.health.value.reason, 'warmup-failed');
      expect(rig.launches, hasLength(2));
      await rig.service.stop();
    });

    test('language is trimmed and passed to --language unchanged', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'whisper-large-v3-turbo-asr-8bit',
        modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
        language: '  Chinese  ',
      );
      final process = await _waitForProcess(rig.processes, 0);
      expect(_argValue(rig.launches.single, '--language'), 'Chinese');
      _emitReady(process, 46701);
      await future;

      final second = rig.service.ensureReady(
        modelId: 'whisper-large-v3-turbo-asr-8bit',
        modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
        language: 'zh',
      );
      final p2 = await _waitForProcess(rig.processes, 1);
      expect(_argValue(rig.launches[1], '--language'), 'zh');
      _emitReady(p2, 46702);
      await second;
      expect(rig.launches, hasLength(2));
      await rig.service.stop();
    });

    test(
      'helper-reported invalid-language fails closed as a start failure',
      () async {
        final rig = _Rig(
          retryBase: const Duration(milliseconds: 2),
          maxRestartAttempts: 1,
        );
        final future = rig.service.ensureReady(
          modelId: 'whisper-large-v3-turbo-asr-8bit',
          modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
          language: 'zh',
        );
        for (var i = 0; i < 2; i++) {
          final process = await _waitForProcess(rig.processes, i);
          process.emit('pcm2text starting');
          process.emit('pcm2text failed {"reason":"invalid-language"}');
          process.finish(1);
          await _settle();
        }
        await expectLater(
          future,
          _isEngineException(
            reason: TranscriptionEngineReasons.invalidLanguage,
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.retryLater,
          ),
        );
        expect(rig.launches, hasLength(2));
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(
          rig.service.health.value.reason,
          TranscriptionEngineReasons.invalidLanguage,
        );
        expect(rig.platform.begunIds, isEmpty);
        await rig.service.stop();
      },
    );
  });

  group('switching and lifecycle', () {
    test(
      'changing model or parameters stops old helper before spawning new one',
      () async {
        final rig = _Rig();
        final firstFuture = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh',
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        _emitReady(p1, 41001);
        final e1 = await firstFuture;
        await _waitUntil(
          () => rig.platform.begunIds.length == 1,
          description: 'first activity begin',
        );

        final secondFuture = rig.service.ensureReady(
          modelId: 'm2',
          modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
          language: 'en',
          maxSeconds: 120,
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(rig.launches, hasLength(2));
        expect(p1.kills, <ProcessSignal>[ProcessSignal.sigterm]);
        expect(p1.isFinished, isTrue);
        expect(
          _argValue(rig.launches[1], '--model'),
          '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
        );
        expect(_argValue(rig.launches[1], '--language'), 'en');
        expect(_argValue(rig.launches[1], '--max-seconds'), '120');
        expect(rig.launches[1], isNot(contains('--threads')));
        expect(rig.launches[1], isNot(contains('--lib-dir')));
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.starting,
        );
        _emitReady(p2, 41002);
        final e2 = await secondFuture;
        expect(e2.baseUrl.port, 41002);
        expect(e2.token, isNot(e1.token));
        await _waitUntil(
          () => rig.platform.begunIds.length == 2,
          description: 'second activity begin',
        );
        expect(rig.platform.endedIds, <int>[rig.platform.begunIds.first]);
        await rig.service.stop();
      },
    );

    test('a differing ensureReady supersedes a pending start and kills the old helper', () async {
      final rig = _Rig();
      final a = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p1 = await _waitForProcess(rig.processes, 0);
      final b = rig.service.ensureReady(
        modelId: 'm2',
        modelPath: '/tmp/models/whisper-large-v3-turbo-asr-8bit/model',
      );
      await expectLater(
        a,
        _isEngineException(
          reason: TranscriptionEngineReasons.superseded,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
      final p2 = await _waitForProcess(rig.processes, 1);
      expect(p1.kills, contains(ProcessSignal.sigterm));
      _emitReady(p2, 42002);
      final endpoint = await b;
      expect(endpoint.baseUrl.port, 42002);
      expect(rig.launches, hasLength(2));
      await rig.service.stop();
    });

    test('idle-exit is a normal stop without restarts and a later ensureReady starts fresh', () async {
      final rig = _Rig(retryBase: const Duration(milliseconds: 10));
      final first = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p1 = await _waitForProcess(rig.processes, 0);
      _emitReady(p1, 45001);
      final e1 = await first;
      await _waitUntil(
        () => rig.platform.begunIds.isNotEmpty,
        description: 'activity begin',
      );
      p1.emit('pcm2text idle-exit');
      p1.finish(0);
      await _waitUntil(
        () =>
            rig.service.health.value.state == TranscriptionEngineState.stopped,
        description: 'stopped after idle-exit',
      );
      await _settle();
      expect(rig.service.health.value.port, isNull);
      expect(rig.platform.endedIds, <int>[rig.platform.begunIds.single]);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(rig.launches, hasLength(1));
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);

      final second = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p2 = await _waitForProcess(rig.processes, 1);
      _emitReady(p2, 45002);
      final e2 = await second;
      expect(e2.baseUrl.port, 45002);
      expect(e2.token, isNot(e1.token));
      expect(rig.launches, hasLength(2));
      await rig.service.stop();
    });

    test(
      'releaseNow stops the helper, releases activity and allows a fresh start',
      () async {
        final rig = _Rig();
        final first = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        _emitReady(p1, 47010);
        final e1 = await first;
        await _waitUntil(
          () => rig.platform.begunIds.isNotEmpty,
          description: 'activity begin',
        );
        await rig.service.releaseNow();
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.stopped,
        );
        expect(rig.service.health.value.port, isNull);
        expect(p1.kills, <ProcessSignal>[ProcessSignal.sigterm]);
        expect(rig.platform.endedIds, <int>[rig.platform.begunIds.single]);

        final second = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        _emitReady(p2, 47011);
        final e2 = await second;
        expect(e2.baseUrl.port, 47011);
        expect(e2.token, isNot(e1.token));
        expect(rig.launches, hasLength(2));
        await rig.service.stop();
      },
    );
  });

  group('timeouts, failures and restart budget', () {
    test(
      'ready timeout fails with reason and terminates the stuck helper',
      () async {
        final rig = _Rig(
          readyTimeout: const Duration(milliseconds: 40),
          retryBase: const Duration(milliseconds: 5),
        );
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        await expectLater(
          future,
          _isEngineException(
            reason: TranscriptionEngineReasons.readyTimeout,
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.retryLater,
          ),
        );
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(
          rig.service.health.value.reason,
          TranscriptionEngineReasons.readyTimeout,
        );
        expect(
          rig.service.health.value.nextStep,
          TranscriptionEngineNextSteps.retryLater,
        );
        await _waitUntil(
          () => process.kills.contains(ProcessSignal.sigterm),
          description: 'stuck helper terminated',
        );
        await rig.service.stop();
        expect(process.isFinished, isTrue);
        expect(rig.launches, hasLength(1));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(rig.launches, hasLength(1));
      },
    );

    test('a backoff restart arms a fresh ready timer and fails when the restarted helper hangs', () async {
      final rig = _Rig(
        readyTimeout: const Duration(milliseconds: 40),
        retryBase: const Duration(milliseconds: 5),
        maxRestartAttempts: 1,
      );
      final firstFuture = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p1 = await _waitForProcess(rig.processes, 0);
      _emitReady(p1, 48001);
      final endpoint = await firstFuture;
      expect(endpoint.baseUrl.port, 48001);
      await _waitUntil(
        () => rig.platform.begunIds.isNotEmpty,
        description: 'first activity begin',
      );

      p1.finish(1);
      final p2 = await _waitForProcess(rig.processes, 1);
      await _waitUntil(
        () =>
            rig.service.health.value.state == TranscriptionEngineState.failed &&
            rig.service.health.value.reason ==
                TranscriptionEngineReasons.readyTimeout,
        description: 'restarted helper ready timeout enters failed',
      );
      expect(rig.launches, hasLength(2));
      expect(
        rig.service.health.value.nextStep,
        TranscriptionEngineNextSteps.retryLater,
      );
      expect(p2.kills, contains(ProcessSignal.sigterm));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(rig.launches, hasLength(2));

      final recovery = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p3 = await _waitForProcess(rig.processes, 2);
      _emitReady(p3, 48003);
      final recovered = await recovery;
      expect(recovered.baseUrl.port, 48003);
      await rig.service.stop();
    });

    test('a ready run cancels its per-run ready timer', () async {
      final rig = _Rig(readyTimeout: const Duration(milliseconds: 30));
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final p1 = await _waitForProcess(rig.processes, 0);
      _emitReady(p1, 48011);
      final endpoint = await future;
      expect(endpoint.baseUrl.port, 48011);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);
      expect(rig.launches, hasLength(1));
      expect(p1.kills, isEmpty);
      await rig.service.stop();
    });

    test(
      'failed marker reason propagates and restarts are capped at five',
      () async {
        final rig = _Rig(
          retryBase: const Duration(milliseconds: 5),
          readyTimeout: const Duration(seconds: 3),
        );
        final states = <TranscriptionEngineHealth>[];
        rig.service.health.addListener(
          () => states.add(rig.service.health.value),
        );
        final stopwatch = Stopwatch()..start();
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final tokens = <String>[];
        for (var i = 0; i < 6; i++) {
          final process = await _waitForProcess(rig.processes, i);
          tokens.add(await _waitForStdinToken(process));
          process.emit('pcm2text starting');
          process.emit(
            'pcm2text failed {"reason":"model load failed: file not found"}',
          );
          process.finish(1);
          await _settle();
        }
        await expectLater(
          future,
          _isEngineException(
            reason: 'model load failed: file not found',
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.retryLater,
          ),
        );
        expect(
          rig.launches,
          hasLength(6),
          reason: 'initial start + five restarts',
        );
        expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(100));
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(
          rig.service.health.value.reason,
          'model load failed: file not found',
        );
        expect(
          rig.service.health.value.nextStep,
          TranscriptionEngineNextSteps.retryLater,
        );
        expect(rig.service.health.value.retrying, isFalse);
        expect(
          states.any(
            (h) =>
                h.state == TranscriptionEngineState.failed &&
                h.retrying &&
                h.nextStep == TranscriptionEngineNextSteps.retrying,
          ),
          isTrue,
        );
        expect(rig.platform.begunIds, isEmpty);
        expect(tokens.toSet(), hasLength(6));
        expect(rig.launches.every((args) => !args.contains('--token')), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(rig.launches, hasLength(6));
        await rig.service.stop();
      },
    );

    test(
      'unexpected exits back off and enter failed after five restarts',
      () async {
        final rig = _Rig(retryBase: const Duration(milliseconds: 2));
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        for (var i = 0; i < 6; i++) {
          final process = await _waitForProcess(rig.processes, i);
          process.emit('pcm2text starting');
          process.finish(1);
        }
        await expectLater(
          future,
          _isEngineException(
            reason: TranscriptionEngineReasons.exited,
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.retryLater,
          ),
        );
        expect(rig.launches, hasLength(6));
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(
          rig.service.health.value.reason,
          TranscriptionEngineReasons.exited,
        );
        expect(
          rig.service.health.value.nextStep,
          TranscriptionEngineNextSteps.retryLater,
        );
        expect(rig.service.health.value.retrying, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(rig.launches, hasLength(6));
        await rig.service.stop();
      },
    );

    test('the restart budget is a rolling ten-minute window', () async {
      var now = DateTime.utc(2026, 1, 1, 12);
      final rig = _Rig(
        retryBase: const Duration(milliseconds: 2),
        now: () => now,
      );
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      for (var i = 0; i < 5; i++) {
        final process = await _waitForProcess(rig.processes, i);
        process.finish(1);
      }
      final sixth = await _waitForProcess(rig.processes, 5);
      now = now.add(const Duration(minutes: 11));
      sixth.finish(1);
      final seventh = await _waitForProcess(rig.processes, 6);
      _emitReady(seventh, 47020);
      final endpoint = await future;
      expect(endpoint.baseUrl.port, 47020);
      expect(rig.launches, hasLength(7));
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);
      await rig.service.stop();
    });

    test('helper failure reasons and logs never contain the token', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      final token = await _waitForStdinToken(process);
      expect(rig.launches.single, isNot(contains('--token')));
      expect(rig.launches.single, contains('--token-stdin'));
      process.emit('pcm2text starting');
      process.emit('pcm2text ready {"port":51111}');
      final endpoint = await future;
      expect(endpoint.token, token);
      expect(endpoint.toString(), isNot(contains(token)));

      process.emit('echo args --token $token');
      process.emit('raw $token X-D3200-Token: $token');
      process.emit('pcm2text failed {"reason":"failed with $token"}');
      await _waitUntil(
        () => rig.service.health.value.state == TranscriptionEngineState.failed,
        description: 'failed state',
      );
      final reason = rig.service.health.value.reason;
      expect(reason, isNotNull);
      expect(reason, contains('failed with'));
      expect(reason, isNot(contains(token)));
      expect(rig.service.health.value.toString(), isNot(contains(token)));

      final joined = rig.logs.join('\n');
      expect(joined, isNot(contains(token)));
      expect(joined, contains('[redacted]'));
      await rig.service.stop();
      expect(rig.logs.join('\n'), isNot(contains(token)));
    });

    test('malformed failed markers fall back to a stable reason', () async {
      final rig = _Rig();
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      process.emit('pcm2text starting');
      process.emit('an unrelated diagnostic line');
      process.emit('pcm2text failed not-json');
      await _waitUntil(
        () => rig.service.health.value.state == TranscriptionEngineState.failed,
        description: 'failed state',
      );
      expect(
        rig.service.health.value.reason,
        TranscriptionEngineReasons.failed,
      );
      expect(rig.logs.join('\n'), contains('unrelated diagnostic line'));
      await rig.service.stop();
      await expectLater(
        future,
        _isEngineException(
          reason: TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    });

    test('failed marker terminates a helper that does not exit instead of waiting for ready timeout', () async {
      final rig = _Rig(
        readyTimeout: const Duration(seconds: 2),
        retryBase: const Duration(milliseconds: 5),
      );
      final stopwatch = Stopwatch()..start();
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      for (var i = 0; i < 6; i++) {
        final process = await _waitForProcess(rig.processes, i);
        process.emit('pcm2text starting');
        process.emit('pcm2text failed {"reason":"model load failed"}');
        await _waitUntil(
          () => process.kills.contains(ProcessSignal.sigterm),
          description: 'failed helper terminated #$i',
        );
      }
      await expectLater(
        future,
        _isEngineException(
          reason: 'model load failed',
          key: TranscriptionEngineErrorKeys.startFailed,
          nextStep: TranscriptionEngineNextSteps.retryLater,
        ),
      );
      stopwatch.stop();
      expect(rig.launches, hasLength(6));
      expect(
        stopwatch.elapsedMilliseconds,
        lessThan(1500),
        reason: 'must fail through the backoff budget, not the ready timeout',
      );
      expect(rig.service.health.value.state, TranscriptionEngineState.failed);
      expect(rig.service.health.value.reason, 'model load failed');
      expect(
        rig.service.health.value.nextStep,
        TranscriptionEngineNextSteps.retryLater,
      );
      await rig.service.stop();
    });
  });

  group('stop, SIGTERM/SIGKILL and start/stop races', () {
    test(
      'stop is graceful when helper exits on SIGTERM and is idempotent',
      () async {
        final rig = _Rig();
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        _emitReady(process, 47001);
        await future;
        await _waitUntil(
          () => rig.platform.begunIds.isNotEmpty,
          description: 'activity begin',
        );

        await rig.service.stop(grace: const Duration(milliseconds: 100));
        expect(process.kills, <ProcessSignal>[ProcessSignal.sigterm]);
        expect(process.isFinished, isTrue);
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.stopped,
        );
        expect(rig.platform.endedIds, <int>[rig.platform.begunIds.single]);

        await _settle();
        await rig.service.stop();
        expect(process.kills, <ProcessSignal>[ProcessSignal.sigterm]);
        expect(rig.platform.endedIds, hasLength(1));
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.stopped,
        );
      },
    );

    test('stop escalates to SIGKILL after the grace period when helper ignores SIGTERM', () async {
      final rig = _Rig(exitOnSigterm: false, exitOnSigkill: true);
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      _emitReady(process, 47002);
      await future;
      await _waitUntil(
        () => rig.platform.begunIds.isNotEmpty,
        description: 'activity begin',
      );

      final clock = Stopwatch()..start();
      final stopFuture = rig.service.stop(
        grace: const Duration(milliseconds: 100),
      );
      await _waitUntil(
        () => process.kills.contains(ProcessSignal.sigterm),
        description: 'SIGTERM',
      );
      expect(process.kills, isNot(contains(ProcessSignal.sigkill)));
      await stopFuture;
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(80));
      expect(process.kills, <ProcessSignal>[
        ProcessSignal.sigterm,
        ProcessSignal.sigkill,
      ]);
      expect(process.isFinished, isTrue);
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);
      expect(rig.platform.endedIds, <int>[rig.platform.begunIds.single]);
    });

    test('stop during an in-flight spawn fails the waiter and kills the late process', () async {
      final spawnCompleter = Completer<Process>();
      final rig = _Rig(customLauncher: (_) => spawnCompleter.future);
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      await _waitUntil(
        () => rig.launches.isNotEmpty,
        description: 'launcher invoked',
      );
      final stopFuture = rig.service.stop(
        grace: const Duration(milliseconds: 30),
      );
      await expectLater(
        future,
        _isEngineException(
          reason: TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
      await stopFuture;
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);

      final late = _FakeProcess();
      spawnCompleter.complete(late);
      await _waitUntil(
        () => late.kills.contains(ProcessSignal.sigterm),
        description: 'late process terminated',
      );
      await _settle();
      expect(late.isFinished, isTrue);
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);
    });

    test(
      'ensureReady during an in-flight stop waits for stop then starts fresh',
      () async {
        final rig = _Rig(exitOnSigterm: false, exitOnSigkill: true);
        final first = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final p1 = await _waitForProcess(rig.processes, 0);
        _emitReady(p1, 47003);
        final e1 = await first;
        await _waitUntil(
          () => rig.platform.begunIds.isNotEmpty,
          description: 'activity begin',
        );

        final stopFuture = rig.service.stop(
          grace: const Duration(milliseconds: 60),
        );
        final second = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final p2 = await _waitForProcess(rig.processes, 1);
        expect(p1.kills, <ProcessSignal>[
          ProcessSignal.sigterm,
          ProcessSignal.sigkill,
        ]);
        _emitReady(p2, 47004);
        final e2 = await second;
        await stopFuture;
        expect(e2.baseUrl.port, 47004);
        expect(e2.token, isNot(e1.token));
        expect(rig.launches, hasLength(2));
        await _waitUntil(
          () => rig.platform.begunIds.length == 2,
          description: 'second activity begin',
        );
        expect(rig.platform.endedIds, <int>[rig.platform.begunIds.first]);
        await rig.service.stop();
      },
    );
  });

  group('anti-sleep activity', () {
    test(
      'activity begins once on ready and ends once across repeat release/stop',
      () async {
        final rig = _Rig();
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        _emitReady(process, 48001);
        await future;
        await _waitUntil(
          () => rig.platform.begunIds.isNotEmpty,
          description: 'activity begin',
        );
        process.emit('pcm2text ready {"port":48002}');
        await _settle();
        expect(rig.platform.beginCalls, 1);
        expect(rig.platform.beginReasons, <String>['Local transcription']);
        final id = rig.platform.begunIds.single;

        await rig.service.releaseNow();
        await _settle();
        expect(rig.platform.endedIds, <int>[id]);
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.stopped,
        );
        await rig.service.releaseNow();
        await rig.service.stop();
        await _settle();
        expect(rig.platform.endedIds, <int>[id]);
        expect(process.kills, <ProcessSignal>[ProcessSignal.sigterm]);
      },
    );

    test('activity begin failure does not prevent readiness', () async {
      final platform = _FakePlatform()..beginError = StateError('begin failed');
      final rig = _Rig(platform: platform);
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      _emitReady(process, 48003);
      final endpoint = await future;
      await _settle();
      expect(endpoint.baseUrl.port, 48003);
      expect(rig.service.health.value.state, TranscriptionEngineState.ready);
      expect(platform.begunIds, isEmpty);
      expect(rig.logs.join('\n'), contains('activity begin failed'));
      await rig.service.stop();
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);
    });

    test('activity end failure does not break stop', () async {
      final platform = _FakePlatform()..endError = StateError('end failed');
      final rig = _Rig(platform: platform);
      final future = rig.service.ensureReady(
        modelId: 'm1',
        modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
      );
      final process = await _waitForProcess(rig.processes, 0);
      _emitReady(process, 48005);
      await future;
      await _waitUntil(
        () => platform.begunIds.isNotEmpty,
        description: 'activity begin',
      );
      await rig.service.releaseNow();
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);
      expect(platform.endedIds, <int>[platform.begunIds.single]);
      expect(rig.logs.join('\n'), contains('activity end failed'));
    });

    test(
      'stop racing an in-flight beginActivity still ends the returned id once',
      () async {
        final gate = Completer<void>();
        final platform = _FakePlatform()..beginGate = gate;
        final rig = _Rig(platform: platform);
        final future = rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        );
        final process = await _waitForProcess(rig.processes, 0);
        _emitReady(process, 48004);
        await future;
        await _waitUntil(
          () => platform.beginReasons.isNotEmpty,
          description: 'beginActivity entered',
        );
        expect(platform.begunIds, isEmpty);

        await rig.service.stop(grace: const Duration(milliseconds: 40));
        expect(
          rig.service.health.value.state,
          TranscriptionEngineState.stopped,
        );
        expect(platform.endedIds, isEmpty);

        gate.complete();
        await _waitUntil(
          () => platform.endedIds.isNotEmpty,
          description: 'late activity cleanup',
        );
        await _settle();
        expect(platform.begunIds, hasLength(1));
        expect(platform.endedIds, <int>[platform.begunIds.single]);
      },
    );
  });

  group('errors and input validation', () {
    test(
      'missing bundled helper fails as not bundled without spawning',
      () async {
        final rig = _Rig(
          helperPath: '/nonexistent/pcm2text-for-test',
          withLauncher: false,
        );
        await expectLater(
          rig.service.ensureReady(
            modelId: 'm1',
            modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          ),
          _isEngineException(
            reason: TranscriptionEngineReasons.notBundled,
            key: TranscriptionEngineErrorKeys.startFailed,
            nextStep: TranscriptionEngineNextSteps.reinstallApp,
          ),
        );
        expect(rig.launches, isEmpty);
        expect(rig.service.health.value.state, TranscriptionEngineState.failed);
        expect(
          rig.service.health.value.reason,
          TranscriptionEngineReasons.notBundled,
        );
        expect(
          rig.service.health.value.nextStep,
          TranscriptionEngineNextSteps.reinstallApp,
        );
        expect(rig.logs.join('\n'), contains('helper not bundled'));
      },
    );

    test('invalid requests fail closed without spawning', () async {
      final rig = _Rig();
      await expectLater(
        rig.service.ensureReady(
          modelId: ' ',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidModelId,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(modelId: 'm1', modelPath: '   '),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidModelPath,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh;rm',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidLanguage,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          idleTimeoutSeconds: -1,
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidIdleTimeout,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: 'bad\u0000context',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidContext,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: 'line\nbreak',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidContext,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: List.filled(2049, 'a').join(),
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidContext,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          context: List.filled(683, '中').join(),
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidContext,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          maxSeconds: -1,
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidMaxSeconds,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          maxSeconds: 86401,
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidMaxSeconds,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'zh en',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidLanguage,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
          language: 'a' * 33,
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidLanguage,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model\u0000suffix',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.invalidModelPath,
          key: TranscriptionEngineErrorKeys.startFailed,
        ),
      );
      expect(rig.launches, isEmpty);
      expect(rig.processes, isEmpty);
      expect(rig.service.health.value.state, TranscriptionEngineState.stopped);
    });

    test('launcher exceptions retry then fail with a startFailed key and no token in logs', () async {
      final tokens = <String>[];
      final rig = _Rig(
        retryBase: const Duration(milliseconds: 2),
        tokenFactory: () {
          final token = 'token-${tokens.length}-${'a' * 32}';
          tokens.add(token);
          return token;
        },
        customLauncher: (args) async {
          expect(args, contains('--token-stdin'));
          expect(args, isNot(contains('--token')));
          throw StateError('boom');
        },
      );
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.spawnFailed,
          key: TranscriptionEngineErrorKeys.startFailed,
          nextStep: TranscriptionEngineNextSteps.retryLater,
        ),
      );
      expect(rig.launches, hasLength(6));
      expect(tokens, hasLength(6));
      expect(tokens.toSet(), hasLength(6));
      final joined = rig.logs.join('\n');
      for (final token in tokens) {
        expect(joined, isNot(contains(token)));
      }
      expect(rig.service.health.value.state, TranscriptionEngineState.failed);
      expect(
        rig.service.health.value.reason,
        TranscriptionEngineReasons.spawnFailed,
      );
      expect(
        rig.service.health.value.nextStep,
        TranscriptionEngineNextSteps.retryLater,
      );
    });

    test('disposed service rejects ensureReady', () async {
      final rig = _Rig();
      await rig.service.dispose();
      await expectLater(
        rig.service.ensureReady(
          modelId: 'm1',
          modelPath: '/tmp/models/qwen3-asr-0.6b-8bit/model',
        ),
        _isEngineException(
          reason: TranscriptionEngineReasons.disposed,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
      expect(rig.launches, isEmpty);
      // dispose is idempotent.
      await rig.service.dispose();
    });
  });
}
