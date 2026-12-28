// Local engine live startup: switching the active profile while the engine
// is gated cancels the take silently, like an explicit service stop.
//
// Switching away from the local engine profile stops the engine supervisor.
// TranscriptionEngineService.stop() fails pending ensureReady waiters with an
// engine-stopped exception; the gated take must be cancelled before that
// rejection (no terminal event, no health failure, no upload) rather than
// reporting the stop as an engine failure. A genuine engine start failure
// inside the stop-wait budget still surfaces one explicit error.
//
// Offline: loopback port 0 sockets only, temporary directories only, synthetic
// audio only.
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart';
import '../support/local_engine_stub.dart';

/// 2.5 s of synthetic speech-level PCM at the tap rate (48 kHz mono PCM16).
Uint8List _speechPcm({int milliseconds = 2500}) =>
    pcm16(milliseconds, amplitude: 1000);

/// [LocalEngineStub] whose [stop] models the real supervisor: pending
/// `ensureReady` waiters fail with an `engine-stopped` exception.
class _StoppingStub extends LocalEngineStub {
  _StoppingStub({required super.baseUrl, super.readyGate, required this.gate});

  final Completer<void> gate;

  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) async {
    if (!gate.isCompleted) {
      gate.completeError(
        const TranscriptionEngineException(
          TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    }
    await super.stop(grace: grace);
  }
}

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

class _Env {
  _Env({
    required this.tempDir,
    required this.server,
    required this.tap,
    required this.stub,
    required this.service,
    required this.gate,
  });

  final Directory tempDir;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final _StoppingStub stub;
  final AsrService service;
  final Completer<void> gate;

  Future<void> dispose() async {
    await service.dispose();
    await stub.dispose();
    await tap.close();
    await server.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (!gate.isCompleted) {
      gate.completeError(
        const TranscriptionEngineException(
          TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    }
    await pumpEventQueue();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<_Env> _boot() async {
  final tempDir = await Directory.systemTemp.createTemp(
    'anker_local_engine_switch_',
  );
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final server = await FakeAsrServer.start();
  final tap = await FakePcmTap.start();
  final gate = Completer<void>();
  final local = localEngineTestProfile();
  final cloud = plainInferenceTestProfile(server.baseUrl, id: 'p_cloud01');
  final store = AsrProfileStore(
    fileResolver: () async => File(p.join(tempDir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'asr_settings.json')),
  );
  await store.save(
    AsrProfilesDocument(
      activeProfileId: local.id,
      profiles: <AsrProfile>[local, cloud],
    ),
  );
  final memory = MemoryAsrSecretBundleStore();
  final journal = const AsrSecretSaveJournal();
  final modelStore = LocalEngineModelStore(
    readyPath: p.join(tempDir.path, 'models'),
  );
  final stub = _StoppingStub(
    baseUrl: Uri.parse(server.baseUrl),
    readyGate: gate.future,
    gate: gate,
  );
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: memory,
    saveJournal: journal,
    pcmPort: tap.port,
    tailDrain: Duration.zero,
    finalTimeout: const Duration(seconds: 5),
    retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    logSink: (_) {},
    transcriptionEngineService: stub,
    transcriptionModelStore: modelStore,
    localEngineStopWaitTimeout: const Duration(seconds: 5),
  );
  server.transcriptionText = (_) => 'speech';
  return _Env(
    tempDir: tempDir,
    server: server,
    tap: tap,
    stub: stub,
    service: service,
    gate: gate,
  );
}

Future<void> _arm(_Env env) async {
  await env.service.loadSettings();
  env.service.startLocalEngineOnDemand();
}

Future<void> _sendAudio(_Env env, List<int> bytes) async {
  await env.tap.waitForClients(1);
  await env.tap.write(bytes);
  await env.tap.drainAndWaitForReconnect();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'switching profiles while a stopped take waits for the engine stays silent',
    () async {
      final env = await _boot();
      addTearDown(env.dispose);
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(501, fileId: 1);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the take stops',
      );
      env.service.stopTake(501);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final switched = await env.service.setActiveProfile('p_cloud01');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await pumpEventQueue();

      final tokenEvents = log.forToken(501);
      print(
        'case=profile_switch_after_stop switched=$switched '
        'events=${tokenEvents.map((e) => '${e.type}:${e.code ?? e.text}').toList()} '
        'requests=${env.server.inferenceRequests} '
        'stopCalls=${env.stub.stopCalls}',
      );
      expect(switched, isTrue);
      expect(
        tokenEvents,
        isEmpty,
        reason: 'a profile switch cancels the waiting take without a terminal event',
      );
      expect(env.server.inferenceRequests, 0);
      expect(env.stub.stopCalls, greaterThanOrEqualTo(1));
    },
  );

  test(
    'switching profiles while a live gated take waits for the engine stays silent',
    () async {
      final env = await _boot();
      addTearDown(env.dispose);
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(502, fileId: 2);
      await _sendAudio(env, _speechPcm());
      expect(
        env.service.health.value,
        isNot(AsrServiceHealth.ready),
        reason: 'the engine is still starting when the profile switches',
      );

      final switched = await env.service.setActiveProfile('p_cloud01');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await pumpEventQueue();

      final tokenEvents = log.forToken(502);
      print(
        'case=profile_switch_live switched=$switched '
        'events=${tokenEvents.map((e) => '${e.type}:${e.code ?? e.text}').toList()} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(switched, isTrue);
      expect(
        tokenEvents,
        isEmpty,
        reason: 'a profile switch cancels the live gated take without an event',
      );
      expect(env.server.inferenceRequests, 0);
    },
  );

  test(
    'turning the active profile off while a stopped take waits stays silent',
    () async {
      final env = await _boot();
      addTearDown(env.dispose);
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      env.service.startTake(503, fileId: 3);
      await _sendAudio(env, _speechPcm());
      env.service.stopTake(503);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final switched = await env.service.setActiveProfile(null);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await pumpEventQueue();

      final tokenEvents = log.forToken(503);
      print(
        'case=profile_off_after_stop switched=$switched '
        'events=${tokenEvents.map((e) => '${e.type}:${e.code ?? e.text}').toList()} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(switched, isTrue);
      expect(tokenEvents, isEmpty);
      expect(env.server.inferenceRequests, 0);
    },
  );

  test(
    'a genuine engine failure inside the stop-wait budget still reports one error',
    () async {
      final env = await _boot();
      addTearDown(env.dispose);
      final log = _EventLog(env.service);
      addTearDown(log.dispose);
      await _arm(env);

      final terminal = log.nextTerminal(504);
      env.service.startTake(504, fileId: 4);
      await _sendAudio(env, _speechPcm());
      env.service.stopTake(504);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      env.stub.failure = const TranscriptionEngineException(
        TranscriptionEngineReasons.spawnFailed,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
      env.gate.complete();
      final event = await terminal;
      await waitUntil(
        () => !env.stub.keepReadyDuringRecording,
        reason: 'keep-ready released after the failure',
      );
      await pumpEventQueue();

      final tokenEvents = log.forToken(504);
      print(
        'case=genuine_failure_after_stop isError=${event.isError} '
        'code=${event.code} '
        'finals=${tokenEvents.where((e) => e.isFinal).length} '
        'errors=${tokenEvents.where((e) => e.isError).length} '
        'requests=${env.server.inferenceRequests}',
      );
      expect(event.isError, isTrue);
      expect(event.code, AsrErrorKeys.localEngineStartFailed);
      expect(tokenEvents.where((e) => e.isFinal), isEmpty);
      expect(tokenEvents.where((e) => e.isError), hasLength(1));
      expect(env.server.inferenceRequests, 0);
    },
  );
}
