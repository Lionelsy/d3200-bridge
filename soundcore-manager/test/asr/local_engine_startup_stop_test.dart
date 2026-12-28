// Local engine live startup: stopping a take before the engine is ready must
// not silently transcribe to nothing.
//
// The audio cached while the local engine starts is fed to inference when the
// engine becomes ready inside the bounded stop-wait budget; an engine start
// failure or an expired budget reports an explicit error instead of an empty
// final. Pure silence and explicit cancellation keep their existing behaviour.
//
// Offline: loopback port 0 sockets only, temporary directories only, synthetic
// audio only. Waits are bounded condition polls or direct stream waits; the
// only short duration is the injected stop-wait budget.
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';
import '../support/local_engine_stub.dart';

/// Error code emitted when the stop-wait budget expires before the engine is
/// ready (the ARB key the code carries).
const String _localEngineNotReadyCode =
    'settingsAsrErrorLocalEngineNotReady';

/// 2.5 s of synthetic speech-level PCM at the tap rate (48 kHz mono PCM16).
Uint8List _speechPcm({int milliseconds = 2500}) =>
    pcm16(milliseconds, amplitude: 1000);

/// Subscribes to [AsrService.events] before a take starts so no terminal event
/// can be missed, and records every event in delivery order.
class _EventLog {
  _EventLog(this.service) {
    _subscription = service.events.listen(events.add);
  }

  final AsrService service;
  final List<AsrEvent> events = <AsrEvent>[];
  late final StreamSubscription<AsrEvent> _subscription;

  Future<void> dispose() => _subscription.cancel();

  List<AsrEvent> forToken(int token) =>
      events.where((event) => event.takeToken == token).toList(growable: false);

  /// Resolves with the first final or error event for [token]. Call before
  /// starting or stopping the take.
  Future<AsrEvent> nextTerminal(
    int token, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    return service.events
        .firstWhere(
          (event) => event.takeToken == token && (event.isFinal || event.isError),
        )
        .timeout(timeout);
  }
}

/// Boots the shared local-engine harness and registers disposal.
Future<LocalEngineHarness> _boot({
  Future<void>? readyGate,
  Duration? localEngineStopWaitTimeout,
  Duration tailDrain = Duration.zero,
}) async {
  final env = await LocalEngineHarness.boot(
    readyGate: readyGate,
    localEngineStopWaitTimeout: localEngineStopWaitTimeout,
    tailDrain: tailDrain,
  );
  addTearDown(env.dispose);
  env.server.transcriptionText = (_) => 'speech';
  return env;
}

/// Loads settings and arms the local engine profile for on-demand starts.
Future<void> _arm(LocalEngineHarness env) async {
  await env.service.loadSettings();
  env.service.startLocalEngineOnDemand();
}

/// Writes [bytes] and waits for the deterministic PcmTap barrier proving the
/// session consumed every byte.
Future<void> _sendAudio(LocalEngineHarness env, List<int> bytes) async {
  await env.tap.waitForClients(1);
  await env.tap.write(bytes);
  await env.tap.drainAndWaitForReconnect();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP to FakeAsrServer (the widget-test binding replaces the
  // global HttpClient with a mock that never reaches a server).
  HttpOverrides.global = null;

  test(
    'stop before the local engine is ready still transcribes the cached audio',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(501);
      env.service.startTake(501, fileId: 1);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the take stops',
      );
      expect(env.stub.ensureReadyCalls, 1);

      final stopwatch = Stopwatch()..start();
      env.service.stopTake(501);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gate.complete();
      final event = await terminal;
      stopwatch.stop();

      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the take',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(501);
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      final errors = tokenEvents.where((e) => e.isError).toList();
      final wav = env.server.inferenceBatches.isEmpty
          ? null
          : env.server.inferenceBatches.single.wav;
      print(
        'case=stop_before_ready final=${event.isFinal} '
        'finals=${finals.length} errors=${errors.length} '
        'requests=${env.server.inferenceRequests} '
        'wavDataBytes=${wav?.dataLength} '
        'wavMs=${wav?.duration.inMilliseconds} '
        'elapsedMs=${stopwatch.elapsedMilliseconds}',
      );

      expect(event.isFinal, isTrue, reason: 'the take ends with a final');
      expect(
        event.text ?? '',
        contains('speech'),
        reason: 'audio cached during engine startup must reach the engine',
      );
      expect(errors, isEmpty);
      expect(finals, hasLength(1), reason: 'exactly one final');
      expect(env.server.inferenceRequests, 1);
      expect(wav, isNotNull);
      expect(
        wav!.duration,
        greaterThanOrEqualTo(const Duration(seconds: 2)),
        reason: 'the uploaded WAV carries the cached speech',
      );
    },
  );

  test('stop after the local engine is ready transcribes the cached audio', () async {
    final env = await _boot();
    final log = _EventLog(env.service);
    addTearDown(log.dispose);
    await _arm(env);

    final terminal = log.nextTerminal(502);
    env.service.startTake(502, fileId: 2);
    await env.tap.waitForClients(1);
    await waitUntil(
      () => env.service.health.value == AsrServiceHealth.ready,
      reason: 'local engine live session ready',
    );
    await env.tap.write(_speechPcm());
    await env.tap.drainAndWaitForReconnect();
    env.service.stopTake(502);
    final event = await terminal;
    await waitUntil(
      () => !env.stub.keepReadyDuringRecording,
      reason: 'keep-ready released after the take',
    );
    await pumpEventQueue();

    final tokenEvents = log.forToken(502);
    print(
      'case=stop_after_ready final=${event.isFinal} '
      'errors=${tokenEvents.where((e) => e.isError).length} '
      'requests=${env.server.inferenceRequests}',
    );
    expect(event.isFinal, isTrue);
    expect(event.isError, isFalse);
    expect(event.text ?? '', contains('speech'));
    expect(tokenEvents.where((e) => e.isError), isEmpty);
    expect(env.server.inferenceRequests, 1);
  });

  test(
    'pure silence stopped before the engine is ready keeps the empty final',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(503);
      env.service.startTake(503, fileId: 3);
      await _sendAudio(env, pcm16(2500));
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the silent take stops',
      );

      env.service.stopTake(503);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gate.complete();
      final event = await terminal;
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the take',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(503);
      print(
        'case=silence_before_ready final=${event.isFinal} '
        'textEmpty=${(event.text ?? '').isEmpty} '
        'errors=${tokenEvents.where((e) => e.isError).length} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(event.isFinal, isTrue);
      expect(event.isError, isFalse);
      expect(event.text ?? '', isEmpty);
      expect(tokenEvents.where((e) => e.isError), isEmpty);
      expect(env.server.inferenceRequests, 0);
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the take',
      );
    },
  );

  test('pure silence stopped after ready keeps the empty final', () async {
    final env = await _boot();
    final log = _EventLog(env.service);
    addTearDown(log.dispose);
    await _arm(env);

    final terminal = log.nextTerminal(504);
    env.service.startTake(504, fileId: 4);
    await env.tap.waitForClients(1);
    await waitUntil(
      () => env.service.health.value == AsrServiceHealth.ready,
      reason: 'local engine live session ready',
    );
    await env.tap.write(pcm16(2500));
    await env.tap.drainAndWaitForReconnect();
    env.service.stopTake(504);
    final event = await terminal;
    await waitUntil(
      () => !env.stub.keepReadyDuringRecording,
      reason: 'keep-ready released after the take',
    );
    await pumpEventQueue();

    final tokenEvents = log.forToken(504);
    print(
      'case=silence_after_ready final=${event.isFinal} '
      'textEmpty=${(event.text ?? '').isEmpty} '
      'errors=${tokenEvents.where((e) => e.isError).length} '
      'requests=${env.server.inferenceRequests}',
    );
    expect(event.isFinal, isTrue);
    expect(event.isError, isFalse);
    expect(event.text ?? '', isEmpty);
    expect(tokenEvents.where((e) => e.isError), isEmpty);
    expect(env.server.inferenceRequests, 0);
  });

  test(
    'explicit service stop while the engine is starting emits no terminal',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(505, fileId: 5);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the service stops',
      );

      await env.service.stop();
      gate.complete();
      await waitUntil(
        () => env.stub.health.value.state == TranscriptionEngineState.ready,
        reason: 'late engine ready after explicit cancel',
      );
      await pumpEventQueue();

      print(
        'case=explicit_cancel events=${log.forToken(505).length} '
        'requests=${env.server.inferenceRequests} '
        'keepReady=${env.stub.keepReadyDuringRecording} '
        'stopCalls=${env.stub.stopCalls}',
      );
      expect(log.forToken(505), isEmpty);
      expect(env.server.inferenceRequests, 0);
      expect(env.stub.keepReadyDuringRecording, isFalse);
      expect(env.stub.stopCalls, greaterThanOrEqualTo(1));
    },
  );

  test(
    'a second take starts immediately while the first waits for the engine',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal501 = log.nextTerminal(501);
      env.service.startTake(501, fileId: 1);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the first take stops',
      );

      env.service.stopTake(501);
      // The first take's tap socket closes when its stop freezes the audio;
      // wait for it so the second take's audio reaches only the second take.
      await waitUntil(
        () => env.tap.clientCount == 0,
        reason: 'first take tap socket closed',
      );

      final terminal502 = log.nextTerminal(502);
      final acceptsBefore = env.tap.acceptedCount;
      final startWatch = Stopwatch()..start();
      env.service.startTake(502, fileId: 2);
      final startCallMs = startWatch.elapsedMilliseconds;
      await waitUntil(
        () => env.stub.ensureReadyCalls == 2,
        reason: 'second take asked the engine supervisor',
      );
      await waitUntil(
        () => env.tap.acceptedCount > acceptsBefore && env.tap.clientCount >= 1,
        reason: 'second take connected to the tap',
      );
      await env.tap.write(_speechPcm());
      await env.tap.drainAndWaitForReconnect();
      env.service.stopTake(502);

      final bothWatch = Stopwatch()..start();
      gate.complete();
      final event501 = await terminal501;
      final event502 = await terminal502;
      bothWatch.stop();
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after both takes',
      );
      await pumpEventQueue();

      print(
        'case=second_take startCallMs=$startCallMs '
        'firstFinal=${event501.isFinal} '
        'firstHasSpeech=${(event501.text ?? '').contains('speech')} '
        'secondFinal=${event502.isFinal} '
        'secondHasSpeech=${(event502.text ?? '').contains('speech')} '
        'ensureReadyCalls=${env.stub.ensureReadyCalls} '
        'launches=${env.stub.launches.length} '
        'requests=${env.server.inferenceRequests} '
        'bothElapsedMs=${bothWatch.elapsedMilliseconds}',
      );

      expect(event501.isFinal, isTrue, reason: 'first take ends with a final');
      expect(
        event501.text ?? '',
        contains('speech'),
        reason: 'the stopped first take still transcribes its cached audio',
      );
      expect(event502.isFinal, isTrue, reason: 'second take ends with a final');
      expect(
        event502.text ?? '',
        contains('speech'),
        reason: 'the second take transcribes its audio',
      );
      expect(env.stub.ensureReadyCalls, 2, reason: 'one resolution per take');
      expect(env.stub.launches, hasLength(1), reason: 'one engine launch');
      expect(env.server.inferenceRequests, 2);
    },
  );

  test(
    'an engine start failure after the stop emits one error and no empty final',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(506);
      env.service.startTake(506, fileId: 6);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the take stops',
      );

      env.service.stopTake(506);
      env.stub.failure = const TranscriptionEngineException(
        TranscriptionEngineReasons.spawnFailed,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
      gate.complete();
      final event = await terminal;
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the failure',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(506);
      final errors = tokenEvents.where((e) => e.isError).toList();
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      print(
        'case=engine_failure_after_stop isError=${event.isError} '
        'code=${event.code} errors=${errors.length} finals=${finals.length} '
        'requests=${env.server.inferenceRequests}',
      );

      expect(
        event.isError,
        isTrue,
        reason: 'an engine start failure is reported as an error event',
      );
      expect(event.code, AsrErrorKeys.localEngineStartFailed);
      expect(errors, hasLength(1));
      expect(finals, isEmpty, reason: 'a failed take never emits an empty final');
      expect(env.server.inferenceRequests, 0);
    },
  );

  test(
    'a stop-wait budget that expires before the engine fails reports not ready once',
    () async {
      final gate = Completer<void>();
      final env = await _boot(
        readyGate: gate.future,
        localEngineStopWaitTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(507);
      env.service.startTake(507, fileId: 7);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the take stops',
      );

      final stopwatch = Stopwatch()..start();
      env.service.stopTake(507);
      final event = await terminal;
      stopwatch.stop();

      expect(
        event.isError,
        isTrue,
        reason: 'an expired stop-wait budget reports an error, not an empty final',
      );
      expect(event.code, _localEngineNotReadyCode);

      // The engine fails later than the expired budget: the late failure must
      // not produce a second terminal event.
      final remaining = const Duration(milliseconds: 300) - stopwatch.elapsed;
      if (remaining > Duration.zero) {
        await Future<void>.delayed(remaining);
      }
      env.stub.failure = const TranscriptionEngineException(
        TranscriptionEngineReasons.spawnFailed,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
      gate.complete();
      await waitUntil(
        () => env.stub.health.value.state == TranscriptionEngineState.failed,
        reason: 'late engine failure observed',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(507);
      final errors = tokenEvents.where((e) => e.isError).toList();
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      print(
        'case=budget_expires_before_failure errorCode=${event.code} '
        'errors=${errors.length} finals=${finals.length} '
        'elapsedMs=${stopwatch.elapsedMilliseconds} '
        'requests=${env.server.inferenceRequests}',
      );

      expect(errors, hasLength(1));
      expect(finals, isEmpty);
      expect(env.server.inferenceRequests, 0);
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the expiry',
      );
    },
  );

  test(
    'explicit cancel while the engine starts stays silent when it later succeeds',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(508, fileId: 8);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the service stops',
      );

      await env.service.stop();
      gate.complete();
      await waitUntil(
        () => env.stub.health.value.state == TranscriptionEngineState.ready,
        reason: 'late engine ready after cancel',
      );
      await pumpEventQueue();

      print(
        'case=cancel_then_ready events=${log.forToken(508).length} '
        'requests=${env.server.inferenceRequests} '
        'keepReady=${env.stub.keepReadyDuringRecording}',
      );
      expect(log.forToken(508), isEmpty);
      expect(env.server.inferenceRequests, 0);
      expect(env.stub.keepReadyDuringRecording, isFalse);
    },
  );

  test(
    'explicit cancel while the engine starts stays silent when it later fails',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(509, fileId: 9);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the service stops',
      );

      await env.service.stop();
      env.stub.failure = const TranscriptionEngineException(
        TranscriptionEngineReasons.spawnFailed,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
      gate.complete();
      await waitUntil(
        () => env.stub.health.value.state == TranscriptionEngineState.failed,
        reason: 'late engine failure after cancel',
      );
      await pumpEventQueue();

      print(
        'case=cancel_then_failure events=${log.forToken(509).length} '
        'requests=${env.server.inferenceRequests} '
        'keepReady=${env.stub.keepReadyDuringRecording}',
      );
      expect(log.forToken(509), isEmpty);
      expect(env.server.inferenceRequests, 0);
      expect(env.stub.keepReadyDuringRecording, isFalse);
    },
  );

  test(
    'resolution that completes during the tail drain transcribes normally',
    () async {
      final gate = Completer<void>();
      final env = await _boot(
        readyGate: gate.future,
        tailDrain: const Duration(milliseconds: 300),
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(510);
      env.service.startTake(510, fileId: 10);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the take stops',
      );

      final stopwatch = Stopwatch()..start();
      env.service.stopTake(510);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gate.complete();
      final event = await terminal;
      stopwatch.stop();
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the take',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(510);
      print(
        'case=ready_during_tail_drain final=${event.isFinal} '
        'isError=${event.isError} '
        'hasSpeech=${(event.text ?? '').contains('speech')} '
        'errors=${tokenEvents.where((e) => e.isError).length} '
        'requests=${env.server.inferenceRequests} '
        'elapsedMs=${stopwatch.elapsedMilliseconds}',
      );
      expect(event.isFinal, isTrue);
      expect(event.isError, isFalse);
      expect(event.text ?? '', contains('speech'));
      expect(tokenEvents.where((e) => e.isError), isEmpty);
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'a never-ready engine reports the stop-wait error without uploading audio',
    () async {
      final gate = Completer<void>();
      final env = await _boot(
        readyGate: gate.future,
        localEngineStopWaitTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(511);
      env.service.startTake(511, fileId: 11);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine never becomes ready',
      );

      final stopwatch = Stopwatch()..start();
      env.service.stopTake(511);
      final event = await terminal;
      stopwatch.stop();
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the expiry',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(511);
      final errors = tokenEvents.where((e) => e.isError).toList();
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      print(
        'case=never_ready isError=${event.isError} code=${event.code} '
        'errors=${errors.length} finals=${finals.length} '
        'requests=${env.server.inferenceRequests} '
        'elapsedMs=${stopwatch.elapsedMilliseconds}',
      );

      expect(
        event.isError,
        isTrue,
        reason: 'the expired budget reports an error, not an empty final',
      );
      expect(event.code, _localEngineNotReadyCode);
      expect(errors, hasLength(1));
      expect(finals, isEmpty);
      expect(env.server.inferenceRequests, 0);
    },
  );
}
