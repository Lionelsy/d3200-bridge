// API surface for the bounded local-engine stop wait.
//
// Pins the default stop-wait budget constant, the injectable budget parameter
// on the test constructor, the not-ready error key and its localized rendering
// in the health detail, and the single-terminal guarantee when the engine
// resolution settles after the budget expired or after cancellation.
//
// Offline: loopback port 0 sockets only, temporary directories only, synthetic
// audio only. Waits are bounded condition polls or direct stream waits; the
// only short duration is the injected stop-wait budget.
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/asr_fakes.dart';
import '../support/local_engine_stub.dart';

/// Short stop-wait budget injected by every timeout scenario so the default
/// ten-second budget is never waited out in a test.
const Duration _shortBudget = Duration(milliseconds: 200);

final _zh = lookupAppLocalizations(const Locale('zh'));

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

/// Boots the shared local-engine harness with the short stop-wait budget and
/// registers disposal.
Future<LocalEngineHarness> _boot({Future<void>? readyGate}) async {
  final env = await LocalEngineHarness.boot(
    readyGate: readyGate,
    localEngineStopWaitTimeout: _shortBudget,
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

  test('default stop-wait budget is ten seconds', () {
    expect(
      AsrService.defaultLocalEngineStopWaitTimeout,
      const Duration(seconds: 10),
    );
  });

  test('not-ready error key names the localized not-ready message', () {
    expect(
      AsrErrorKeys.localEngineNotReady,
      'settingsAsrErrorLocalEngineNotReady',
    );
    expect(_zh.settingsAsrErrorLocalEngineNotReady, isNotEmpty);
  });

  test('forTesting accepts the additive stop-wait budget parameter', () async {
    final service = AsrService.forTesting(
      pcmPort: 0,
      localEngineStopWaitTimeout: _shortBudget,
    );
    addTearDown(service.dispose);
    expect(service, isA<AsrService>());
  });

  test(
    'a never-ready engine reports one not-ready error without uploads and the next take succeeds',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(701);
      env.service.startTake(701, fileId: 1);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine never becomes ready',
      );

      final stopwatch = Stopwatch()..start();
      env.service.stopTake(701);
      final event = await terminal;
      stopwatch.stop();
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the expired budget',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(701);
      final errors = tokenEvents.where((e) => e.isError).toList();
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      expect(
        event.isError,
        isTrue,
        reason: 'the expired stop-wait budget reports an error',
      );
      expect(event.code, AsrErrorKeys.localEngineNotReady);
      expect(errors, hasLength(1));
      expect(finals, isEmpty);
      expect(env.server.inferenceRequests, 0);
      expect(env.stub.keepReadyCalls, <bool>[true, false]);

      // Complete the engine start afterwards: the late resolution of the
      // failed take must not start a stream, and a fresh take succeeds.
      gate.complete();
      await waitUntil(
        () => env.stub.health.value.state == TranscriptionEngineState.ready,
        reason: 'engine ready after the late release',
      );
      await pumpEventQueue();
      expect(env.server.inferenceRequests, 0);

      final terminal702 = log.nextTerminal(702);
      final acceptsBefore = env.tap.acceptedCount;
      env.service.startTake(702, fileId: 2);
      await waitUntil(
        () => env.tap.acceptedCount > acceptsBefore && env.tap.clientCount >= 1,
        reason: 'second take connected to the tap',
      );
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'second take live session ready',
      );
      await env.tap.write(_speechPcm());
      await env.tap.drainAndWaitForReconnect();
      env.service.stopTake(702);
      final event702 = await terminal702;
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the second take',
      );

      print(
        'case=never_ready_next_take firstError=${event.code} '
        'firstElapsedMs=${stopwatch.elapsedMilliseconds} '
        'firstErrors=${errors.length} firstFinals=${finals.length} '
        'secondFinal=${event702.isFinal} '
        'secondHasSpeech=${(event702.text ?? '').contains('speech')} '
        'ensureReadyCalls=${env.stub.ensureReadyCalls} '
        'launches=${env.stub.launches.length} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(event702.isFinal, isTrue);
      expect(event702.isError, isFalse);
      expect(event702.text ?? '', contains('speech'));
      expect(env.stub.ensureReadyCalls, 2, reason: 'one resolution per take');
      expect(env.stub.launches, hasLength(1), reason: 'one engine launch');
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'the stop-wait error renders the localized not-ready text in the health detail',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(703);
      env.service.startTake(703, fileId: 3);
      await _sendAudio(env, _speechPcm());

      env.service.stopTake(703);
      final event = await terminal;

      print(
        'case=health_detail code=${event.code} '
        'health=${env.service.health.value.name} '
        'detailHasNotReady='
        '${(env.service.healthDetail.value ?? '').contains(_zh.settingsAsrErrorLocalEngineNotReady)}',
      );
      expect(event.isError, isTrue);
      expect(event.code, AsrErrorKeys.localEngineNotReady);
      expect(env.service.health.value, AsrServiceHealth.failed);
      expect(
        env.service.healthDetail.value,
        contains(_zh.settingsAsrErrorLocalEngineNotReady),
      );
    },
  );

  test(
    'an engine failure inside the stop-wait budget emits one error without the not-ready code',
    () async {
      final gate = Completer<void>();
      final env = await _boot(readyGate: gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(704);
      env.service.startTake(704, fileId: 4);
      await _sendAudio(env, _speechPcm());

      env.service.stopTake(704);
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

      final tokenEvents = log.forToken(704);
      final errors = tokenEvents.where((e) => e.isError).toList();
      final finals = tokenEvents.where((e) => e.isFinal).toList();
      print(
        'case=failure_inside_budget code=${event.code} '
        'errors=${errors.length} finals=${finals.length} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(event.isError, isTrue);
      expect(event.code, AsrErrorKeys.localEngineStartFailed);
      expect(event.code, isNot(AsrErrorKeys.localEngineNotReady));
      expect(errors, hasLength(1));
      expect(finals, isEmpty);
      expect(env.server.inferenceRequests, 0);
    },
  );

  test('a late engine resolution after the budget expiry is a no-op', () async {
    final gate = Completer<void>();
    final env = await _boot(readyGate: gate.future);
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final log = _EventLog(env.service);
    addTearDown(log.dispose);
    await _arm(env);

    final terminal = log.nextTerminal(705);
    env.service.startTake(705, fileId: 5);
    await _sendAudio(env, _speechPcm());

    env.service.stopTake(705);
    final event = await terminal;
    expect(event.isError, isTrue);
    expect(event.code, AsrErrorKeys.localEngineNotReady);
    await waitUntil(
      () => !env.stub.keepReadyDuringRecording,
      reason: 'keep-ready released after the expired budget',
    );

    // The engine starts successfully after the budget expired: the late
    // resolution must not start a stream or emit a second terminal event.
    gate.complete();
    await waitUntil(
      () => env.stub.health.value.state == TranscriptionEngineState.ready,
      reason: 'late engine ready after the expired budget',
    );
    await pumpEventQueue();
    expect(env.server.inferenceRequests, 0);

    // A shutdown after the terminal event must not emit anything either.
    await env.service.stop();
    await pumpEventQueue();

    final tokenEvents = log.forToken(705);
    final errors = tokenEvents.where((e) => e.isError).toList();
    final finals = tokenEvents.where((e) => e.isFinal).toList();
    print(
      'case=late_resolution_noop errorCode=${event.code} '
      'errors=${errors.length} finals=${finals.length} '
      'requests=${env.server.inferenceRequests} '
      'keepReadyCalls=${env.stub.keepReadyCalls}',
    );
    expect(errors, hasLength(1));
    expect(finals, isEmpty);
    expect(env.server.inferenceRequests, 0);
    expect(env.stub.keepReadyCalls, <bool>[true, false]);
  });
}
