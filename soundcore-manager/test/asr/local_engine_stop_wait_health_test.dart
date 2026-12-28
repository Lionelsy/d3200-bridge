// Local engine live startup: health after a later successful take.
//
// After an engine start failure the service reports failed health. A later
// take whose audio is cached while the engine starts, is stopped before the
// engine is ready and still completes with a transcript inside the stop-wait
// budget is a successful take: health must return to ready instead of keeping
// the previous failure (and its stale error detail), while a take that never
// became ready before stopping still must not raise ready during the stop.
//
// Offline: loopback port 0 sockets only, temporary directories only, synthetic
// audio only.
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

Uint8List _speechPcm({int milliseconds = 2500}) =>
    pcm16(milliseconds, amplitude: 1000);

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

Future<void> _arm(LocalEngineHarness env) async {
  await env.service.loadSettings();
  env.service.startLocalEngineOnDemand();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a successful stop-before-ready take restores ready health after an engine failure',
    () async {
      final gate1 = Completer<void>();
      final gate2 = Completer<void>();
      final env = await LocalEngineHarness.boot(readyGate: gate1.future);
      addTearDown(env.dispose);
      addTearDown(() {
        if (!gate1.isCompleted) gate1.complete();
        if (!gate2.isCompleted) gate2.complete();
      });
      env.server.transcriptionText = (_) => 'speech';
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      // Take 1: the engine start fails inside the stop-wait budget.
      final terminal1 = log.nextTerminal(601);
      env.service.startTake(601, fileId: 1);
      await env.tap.waitForClients(1);
      await env.tap.drainAndWaitForReconnect();
      env.service.stopTake(601);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      env.stub.failure = const TranscriptionEngineException(
        TranscriptionEngineReasons.spawnFailed,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
      gate1.complete();
      final event1 = await terminal1;
      expect(event1.isError, isTrue);
      expect(event1.code, AsrErrorKeys.localEngineStartFailed);
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the failure',
      );
      expect(env.service.health.value, AsrServiceHealth.failed);

      // Take 2: the engine becomes ready inside the stop-wait budget after
      // the take was stopped, and its cached audio is transcribed.
      env.stub.failure = null;
      env.stub.readyGate = gate2.future;
      await waitUntil(
        () => env.tap.clientCount == 0,
        reason: 'first take tap socket closed',
      );
      final acceptsBefore = env.tap.acceptedCount;
      final terminal2 = log.nextTerminal(602);
      env.service.startTake(602, fileId: 2);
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
      env.service.stopTake(602);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate2.complete();
      final event2 = await terminal2;
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the second take',
      );
      await pumpEventQueue();

      print(
        'case=health_after_stop_wait_success '
        'first=error:${event1.code} '
        'second=final:${event2.isFinal} '
        'secondHasSpeech=${(event2.text ?? '').contains('speech')} '
        'requests=${env.server.inferenceRequests} '
        'health=${env.service.health.value.name}',
      );
      expect(event2.isFinal, isTrue);
      expect(event2.text ?? '', contains('speech'));
      expect(env.server.inferenceRequests, 1);
      expect(
        env.service.health.value,
        AsrServiceHealth.ready,
        reason: 'a successful take restores ready health after a failed one',
      );
    },
  );
}
