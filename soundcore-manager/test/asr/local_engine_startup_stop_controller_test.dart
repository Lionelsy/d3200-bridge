// Local engine cold start versus live take stop: controller wiring.
//
// A live take that stops before the local transcription engine is ready must
// still feed the audio cached during the cold start to inference (bounded
// wait), so the transcript lands in both indexes and on disk. An engine start
// failure after the stop emits one explicit error and records a per-recording
// issue hint (never in the menu bar snapshot) that a later final, offline
// transcription, delete, newer take or unavailable recording clears.
//
// Offline: loopback port 0 sockets only, temporary directories only,
// synthetic audio only. Waits are bounded condition polls or direct stream
// waits; the only delays are the injected tail drain and settle turns.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/local_engine_stub.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;

const String _deviceId = 'DEV-ASR';

Uint8List _speechPcm({int milliseconds = 1000, int amplitude = 1000}) =>
    pcm16(milliseconds, amplitude: amplitude);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP to FakeAsrServer (the widget-test binding replaces the
  // global HttpClient with a mock that never reaches a server).
  HttpOverrides.global = null;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_local_engine_startup_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_local_engine_startup_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
    DeviceStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'bound_device.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    await TranscriptStore.debugDrainPendingWrites();
    if (await _journalFile.exists()) await _journalFile.delete();
    final backup = File('${_journalFile.path}.bak');
    if (await backup.exists()) await backup.delete();
    final exports = _testRoot.exportsDir;
    if (await exports.exists()) {
      for (final entity in exports.listSync(recursive: true)) {
        if (entity is Directory) continue;
        try {
          await entity.delete();
        } catch (_) {}
      }
    } else {
      await exports.create(recursive: true);
    }
    final transcripts = _testRoot.transcriptsFile;
    if (await transcripts.exists()) await transcripts.delete();
    final temporary = File('${transcripts.path}.tmp');
    if (await temporary.exists()) await temporary.delete();
  });

  group('local engine stop before ready through the controller', () {
    test(
      'stop before ready stores the transcript when the engine becomes ready',
      () async {
        final gate = Completer<void>();
        final env = await LocalEngineHarness.boot(
          readyGate: gate.future,
          tailDrain: const Duration(milliseconds: 300),
          finalTimeout: const Duration(seconds: 15),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        env.server.transcriptionText = (_) => 'speech';

        final store = _newStore();
        final ble = _FakeBle();
        final c = _controller(ble, store, env.service);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        await env.tap.waitForClients(1);
        await env.tap.write(_speechPcm(milliseconds: 2500));
        await env.tap.drainAndWaitForReconnect();
        expect(
          env.service.health.value,
          isNot(AsrServiceHealth.ready),
          reason: 'the engine is still starting when the take stops',
        );

        await _stopFlow(c, ble);
        expect(
          c.isTranscribingReference(ref),
          isTrue,
          reason: 'the live final stays pending while the engine starts',
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final stopwatch = Stopwatch()..start();
        gate.complete();
        final terminal = await _terminalFor(events, token);
        stopwatch.stop();
        // ignore: avoid_print
        print(
          'stop-before-ready token=$token final=${terminal.isFinal} '
          'error=${terminal.code} requests=${env.server.inferenceRequests} '
          'waitMs=${stopwatch.elapsedMilliseconds}',
        );

        expect(terminal.isFinal, isTrue, reason: 'expected a final event');
        expect(
          terminal.text,
          contains('speech'),
          reason: 'audio cached during the cold start must reach the engine',
        );
        expect(env.server.inferenceRequests, 1);
        expect(c.transcriptsByFileId[fileId], contains('speech'));
        expect(c.transcriptsByPath[path], contains('speech'));
        await _until(
          () => !c.isTranscribingReference(ref),
          reason: 'transcribing settles after the final',
        );
        expect(c.isTranscribingReference(ref), isFalse);
        expect(
          c.recordingView(ref).liveTranscriptionIssueKey,
          isNull,
          reason: 'a successful final leaves no issue hint',
        );
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], contains('speech'));
        expect(persisted.byPath[path], contains('speech'));
      },
    );

    test(
      'engine failure after stop records a live issue and keeps the recording',
      () async {
        final gate = Completer<void>();
        final env = await LocalEngineHarness.boot(
          readyGate: gate.future,
          ensureReadyFailure: const TranscriptionEngineException(
            TranscriptionEngineReasons.spawnFailed,
            key: AsrErrorKeys.localEngineStartFailed,
          ),
          tailDrain: const Duration(milliseconds: 300),
          finalTimeout: const Duration(seconds: 15),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        env.server.transcriptionText = (_) => 'must not be uploaded';

        final store = _newStore();
        final ble = _FakeBle();
        final c = _controller(ble, store, env.service);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();

        await env.tap.waitForClients(1);
        await env.tap.write(_speechPcm(milliseconds: 2500));
        await env.tap.drainAndWaitForReconnect();
        await _stopFlow(c, ble);
        expect(c.isTranscribingReference(ref), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        gate.complete();
        final terminal = await _terminalFor(events, token);
        // ignore: avoid_print
        print(
          'engine-failure-after-stop token=$token final=${terminal.isFinal} '
          'error=${terminal.code} requests=${env.server.inferenceRequests}',
        );

        expect(
          terminal.isError,
          isTrue,
          reason: 'the engine start failure must surface as an error event',
        );
        expect(terminal.code, AsrErrorKeys.localEngineStartFailed);
        final terminals = events
            .where(
              (event) =>
                  event.takeToken == token &&
                  (event.isFinal || event.isError),
            )
            .toList();
        expect(terminals, hasLength(1), reason: 'exactly one terminal event');
        expect(
          events.where((event) => event.takeToken == token && event.isFinal),
          isEmpty,
          reason: 'no empty final is emitted after the error',
        );
        expect(env.server.inferenceRequests, 0);

        await _until(
          () => c.recordingView(ref).liveTranscriptionIssueKey != null,
          reason: 'live transcription issue recorded',
        );
        expect(
          c.recordingView(ref).liveTranscriptionIssueKey,
          AsrErrorKeys.localEngineStartFailed,
        );
        expect(c.isTranscribingReference(ref), isFalse);
        expect(c.transcriptsByFileId[fileId], isNull);
        expect(c.transcriptsByPath[path], isNull);
        expect(
          File(path).existsSync(),
          isTrue,
          reason: 'the recording file is kept for a manual retry',
        );
        expect(File(path).lengthSync(), greaterThan(0));
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], isNull);
        expect(persisted.byPath[path], isNull);

        final snapshotAfter = MenuBarSnapshot.fromController(c).toJson();
        expect(snapshotAfter.keys.toList(), snapshotBefore.keys.toList());
        expect(snapshotAfter.keys, hasLength(25));
      },
    );

    test('a failed local engine start does not block the next take', () async {
      final gate = Completer<void>();
      final env = await LocalEngineHarness.boot(
        readyGate: gate.future,
        ensureReadyFailure: const TranscriptionEngineException(
          TranscriptionEngineReasons.spawnFailed,
          key: AsrErrorKeys.localEngineStartFailed,
        ),
        tailDrain: const Duration(milliseconds: 300),
        finalTimeout: const Duration(seconds: 15),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      env.server.transcriptionText = (_) => 'speech';

      final store = _newStore();
      final ble = _FakeBle();
      final c = _controller(ble, store, env.service);
      final fileId1 = _newFileId();

      await c.setAsrEnabled(true);
      final token1 = await _beginAppTake(
        c,
        ble,
        fileId: fileId1,
        sequences: [0],
      );
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      await env.tap.waitForClients(1);
      await _stopFlow(c, ble);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gate.complete();
      final failed = await _terminalFor(events, token1);
      expect(
        failed.isError,
        isTrue,
        reason: 'the first take reports the engine failure',
      );
      expect(failed.code, AsrErrorKeys.localEngineStartFailed);
      expect(env.service.health.value, AsrServiceHealth.failed);
      await TranscriptStore.debugDrainPendingWrites();
      expect((await TranscriptStore.load()).byFileId[fileId1], isNull);
      await _until(
        () => c.canStartRecording,
        reason: 'a new take may start after the failed stop',
      );

      env.stub.failure = null;
      env.stub.readyGate = null;
      final acceptedBefore = env.tap.acceptedCount;
      final fileId2 = _newFileId();
      final token2 = await _beginAppTake(
        c,
        ble,
        fileId: fileId2,
        sequences: [0],
      );
      expect(token2, isNot(token1));
      await _until(
        () => env.tap.acceptedCount > acceptedBefore,
        reason: 'the second take connects to the audio tap',
      );
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'the second take resolves the engine and restores health',
      );
      await env.tap.write(_speechPcm(milliseconds: 2500));
      await env.tap.drainAndWaitForReconnect();
      await _stopFlow(c, ble);
      final secondFinal = await _terminalFor(events, token2);
      // ignore: avoid_print
      print(
        'next-take token1=$token1 token2=$token2 '
        'ensureReadyCalls=${env.stub.ensureReadyCalls} '
        'health=${env.service.health.value.name}',
      );

      expect(secondFinal.isFinal, isTrue);
      expect(secondFinal.text, contains('speech'));
      await _until(
        () => c.transcriptsByFileId[fileId2] != null,
        reason: 'second transcript stored',
      );
      expect(c.transcriptsByFileId[fileId2], contains('speech'));
      expect(env.service.health.value, AsrServiceHealth.ready);
      expect(env.stub.ensureReadyCalls, 2);
    });
  });

  group('live transcription issue hints', () {
    test('late engine error after delete does not set a hint', () async {
      final store = _newStore();
      final ble = _FakeBle();
      final asr = _FakeAsr();
      final c = _controller(ble, store, asr);
      final fileId = _newFileId();
      await c.setAsrEnabled(true);
      final token = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0, 1],
      );
      final ref = await _currentRef(c, fileId);
      final path = await _exportPath(c, fileId);
      await _stopFlow(c, ble);

      final result = await c.deleteLocalExports([path]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(path).existsSync(), isFalse);

      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _settleEvents();

      expect(
        c.recordingView(ref).liveTranscriptionIssueKey,
        isNull,
        reason: 'a revoked token never records an issue hint',
      );
      expect(c.transcriptsByFileId[fileId], isNull);
    });

    test('old token error at or below the reuse floor does not set a hint', () async {
      final store = _newStore();
      final ble = _FakeBle();
      final asr = _FakeAsr();
      final c = _controller(ble, store, asr);
      final fileId = _newFileId();
      await c.setAsrEnabled(true);
      final token1 = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0],
      );
      final path = await _exportPath(c, fileId);
      await _stopFlow(c, ble);

      await _reuseFileWithNewTake(
        c,
        fileId: fileId,
        path: path,
        oldToken: token1,
      );
      final accepted = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0],
      );
      expect(accepted, isNot(token1));
      final ref2 = await _currentRef(c, fileId);

      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token1,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _settleEvents();
      expect(
        c.recordingView(ref2).liveTranscriptionIssueKey,
        isNull,
        reason: 'a token at or below the reuse floor cannot set a hint',
      );

      // Control: the new take's token is attributable to the recording.
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: accepted,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _until(
        () =>
            c.recordingView(ref2).liveTranscriptionIssueKey ==
            AsrErrorKeys.localEngineStartFailed,
        reason: 'the new token records its hint',
      );
    });

    test('unattributable token, generic code and disabled ASR set no hint', () async {
      final store = _newStore();
      final ble = _FakeBle();
      final asr = _FakeAsr();
      final c = _controller(ble, store, asr);
      final fileId = _newFileId();
      await c.setAsrEnabled(true);
      final token = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0],
      );
      final ref = await _currentRef(c, fileId);
      await _stopFlow(c, ble);

      final foreignToken = _newFileId() + 777;
      expect(foreignToken, isNot(token));
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: foreignToken,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _settleEvents();
      expect(
        c.recordingView(ref).liveTranscriptionIssueKey,
        isNull,
        reason: 'a token never attributed to the recording sets no hint',
      );

      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token,
          fileId: fileId,
          code: AsrErrorKeys.network,
        ),
      );
      await _settleEvents();
      expect(
        c.recordingView(ref).liveTranscriptionIssueKey,
        isNull,
        reason: 'a generic error code is not a local engine issue',
      );

      await c.setAsrEnabled(false);
      expect(c.asrEnabled, isFalse);
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _settleEvents();
      expect(
        c.recordingView(ref).liveTranscriptionIssueKey,
        isNull,
        reason: 'with ASR turned off no issue hint is recorded',
      );
    });

    test('a newer token hint replaces the older hint', () async {
      final store = _newStore();
      final ble = _FakeBle();
      final asr = _FakeAsr();
      final c = _controller(ble, store, asr);
      final fileId = _newFileId();
      await c.setAsrEnabled(true);
      final token1 = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0],
      );
      final ref1 = await _currentRef(c, fileId);
      final path = await _exportPath(c, fileId);
      await _stopFlow(c, ble);
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token1,
          fileId: fileId,
          code: AsrErrorKeys.localEngineNotReady,
        ),
      );
      await _until(
        () =>
            c.recordingView(ref1).liveTranscriptionIssueKey ==
            AsrErrorKeys.localEngineNotReady,
        reason: 'first token sets its hint',
      );

      await _reuseFileWithNewTake(
        c,
        fileId: fileId,
        path: path,
        oldToken: token1,
      );
      final token2 = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0],
      );
      expect(token2, isNot(token1));
      final ref2 = await _currentRef(c, fileId);
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token2,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _until(
        () =>
            c.recordingView(ref2).liveTranscriptionIssueKey ==
            AsrErrorKeys.localEngineStartFailed,
        reason: 'newer token hint replaces the older hint',
      );

      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token1,
          fileId: fileId,
          code: AsrErrorKeys.localEngineNotReady,
        ),
      );
      await _settleEvents();
      expect(
        c.recordingView(ref2).liveTranscriptionIssueKey,
        AsrErrorKeys.localEngineStartFailed,
        reason: 'the superseded token cannot overwrite the newer hint',
      );
    });

    test('delete clears the live transcription issue', () async {
      final store = _newStore();
      final ble = _FakeBle();
      final asr = _FakeAsr();
      final c = _controller(ble, store, asr);
      final fileId = _newFileId();
      await c.setAsrEnabled(true);
      final token = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: [0, 1],
      );
      final ref = await _currentRef(c, fileId);
      final path = await _exportPath(c, fileId);
      await _stopFlow(c, ble);
      asr.emit(
        AsrEvent(
          type: 'error',
          takeToken: token,
          fileId: fileId,
          code: AsrErrorKeys.localEngineStartFailed,
        ),
      );
      await _until(
        () =>
            c.recordingView(ref).liveTranscriptionIssueKey ==
            AsrErrorKeys.localEngineStartFailed,
        reason: 'the issue hint is set before delete',
      );

      final result = await c.deleteLocalExports([path]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(path).existsSync(), isFalse);
      expect(
        c.recordingView(ref).liveTranscriptionIssueKey,
        isNull,
        reason: 'deleting the recording clears its issue hint',
      );
    });

    test(
      'successful offline transcription clears the live transcription issue',
      () async {
        final gate = Completer<void>();
        final env = await LocalEngineHarness.boot(
          readyGate: gate.future,
          ensureReadyFailure: const TranscriptionEngineException(
            TranscriptionEngineReasons.spawnFailed,
            key: AsrErrorKeys.localEngineStartFailed,
          ),
          tailDrain: const Duration(milliseconds: 300),
          finalTimeout: const Duration(seconds: 15),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });

        final store = _newStore();
        final ble = _FakeBle();
        final c = _controller(ble, store, env.service);
        final fileId = _newFileId();
        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        await env.tap.waitForClients(1);
        await _stopFlow(c, ble);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        gate.complete();
        final failed = await _terminalFor(events, token);
        expect(failed.isError, isTrue);
        await _until(
          () =>
              c.recordingView(ref).liveTranscriptionIssueKey ==
              AsrErrorKeys.localEngineStartFailed,
          reason: 'the failed stop records the issue hint',
        );

        env.stub.failure = null;
        env.stub.readyGate = null;
        env.server.transcriptionJson =
            (_) => <String, Object?>{'text': 'offline words'};
        final wavPath = p.join(_testRoot.exportsDir.path, '$fileId.wav');
        await _writeWavIncremental(
          wavPath,
          sampleRate: 16000,
          dataBytes: 32000,
        );
        c.exportedPaths = <String>[wavPath];
        c.localPathsByFileId[fileId] = wavPath;
        final offlineRef = RecordingReference(
          sessionId: ref.sessionId,
          fileId: fileId,
          path: wavPath,
        );

        final outcome = await c.transcribeLocalExport(wavPath);
        // ignore: avoid_print
        print(
          'offline-success status=${outcome.status.name} '
          'requests=${env.server.inferenceRequests}',
        );

        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'offline words');
        expect(env.server.inferenceRequests, 1);
        expect(c.transcriptsByFileId[fileId], 'offline words');
        expect(c.transcriptsByPath[wavPath], 'offline words');
        expect(
          c.recordingView(offlineRef).liveTranscriptionIssueKey,
          isNull,
          reason: 'a successful offline transcription clears the issue hint',
        );
      },
    );

    test(
      'kept existing offline result clears the live transcription issue',
      () async {
        final fileId = _newFileId();
        final wavPath = p.join(_testRoot.exportsDir.path, '$fileId.wav');
        await TranscriptStore.save(
          byPath: <String, String>{wavPath: 'existing complete'},
          byFileId: <int, String>{fileId: 'existing complete'},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
          metadata: <String, TranscriptMetadata>{
            'file:$fileId': const TranscriptMetadata(
              provider: AsrProviderIds.inference,
              sourceLanguage: 'zh',
              revision: 2,
            ),
          },
        );

        final gate = Completer<void>();
        final env = await LocalEngineHarness.boot(
          readyGate: gate.future,
          ensureReadyFailure: const TranscriptionEngineException(
            TranscriptionEngineReasons.spawnFailed,
            key: AsrErrorKeys.localEngineStartFailed,
          ),
          tailDrain: const Duration(milliseconds: 300),
          finalTimeout: const Duration(seconds: 15),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });

        final store = _newStore();
        final ble = _FakeBle();
        final c = _controller(ble, store, env.service, loadPersistedState: true);
        await c.transcriptsReady;
        expect(c.transcriptForFileId(fileId), 'existing complete');
        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        await env.tap.waitForClients(1);
        await _stopFlow(c, ble);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        gate.complete();
        final failed = await _terminalFor(events, token);
        expect(failed.isError, isTrue);
        await _until(
          () =>
              c.recordingView(ref).liveTranscriptionIssueKey ==
              AsrErrorKeys.localEngineStartFailed,
          reason: 'the failed stop records the issue hint',
        );

        env.stub.failure = null;
        env.stub.readyGate = null;
        env.server.transcriptionJson = (_) => <String, Object?>{
          'text': 'partial replacement',
          'truncated': true,
        };
        await _writeWavIncremental(
          wavPath,
          sampleRate: 16000,
          dataBytes: 32000,
        );
        c.exportedPaths = <String>[wavPath];
        c.localPathsByFileId[fileId] = wavPath;
        final offlineRef = RecordingReference(
          sessionId: ref.sessionId,
          fileId: fileId,
          path: wavPath,
        );

        final outcome = await c.transcribeLocalExport(wavPath);
        // ignore: avoid_print
        print(
          'offline-kept-existing status=${outcome.status.name} '
          'requests=${env.server.inferenceRequests}',
        );

        expect(outcome.status, LocalTranscriptionStatus.keptExisting);
        expect(outcome.text, '');
        expect(outcome.partial, isTrue);
        expect(env.server.inferenceRequests, 1);
        expect(c.transcriptsByFileId[fileId], 'existing complete');
        expect(c.transcriptsByPath[wavPath], 'existing complete');
        expect(
          c.recordingView(offlineRef).liveTranscriptionIssueKey,
          isNull,
          reason: 'a kept existing result clears the issue hint',
        );
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], 'existing complete');
        expect(persisted.byPath[wavPath], 'existing complete');
      },
    );
  });
}

// Support helpers.

/// Installs a reuse floor for [fileId] through a superseded take, then resets
/// the stream state so the caller can start a new take on the same file id.
Future<void> _reuseFileWithNewTake(
  RecorderController c, {
  required int fileId,
  required String path,
  required int oldToken,
}) async {
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: false,
      fileId: fileId,
      path: path,
      bytesReceived: 160,
      finalizeReason: RealtimeStreamState.takeSupersededFinalizeReason,
      takeToken: oldToken,
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 30));
  c.handleRealtimeStateForTesting(const RealtimeStreamState());
  await _until(() => c.canStartRecording, reason: 'ready for a new take');
}

Future<AsrEvent> _terminalFor(
  List<AsrEvent> events,
  int token, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  await waitUntil(
    () => events.any(
      (event) =>
          event.takeToken == token && (event.isFinal || event.isError),
    ),
    timeout: timeout,
    reason: 'terminal event for token $token',
  );
  return events.lastWhere(
    (event) => event.takeToken == token && (event.isFinal || event.isError),
  );
}

Future<void> _settleEvents() async {
  await pumpEventQueue();
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

Uint8List _wavHeader(int sampleRate, int dataBytes) {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataBytes, Endian.little);
  return header.buffer.asUint8List();
}

/// Writes a 44-byte header plus payload in at most 64 KiB writes.
Future<void> _writeWavIncremental(
  String path, {
  required int sampleRate,
  required int dataBytes,
}) async {
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(_wavHeader(sampleRate, dataBytes));
    var written = 0;
    while (written < dataBytes) {
      final n = dataBytes - written < 65536 ? dataBytes - written : 65536;
      final chunk = Uint8List(n);
      for (var i = 0; i < n; i++) {
        chunk[i] = (written + i) & 0xFF;
      }
      await sink.writeFrom(chunk);
      written += n;
    }
  } finally {
    await sink.close();
  }
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store,
  AsrService asr, {
  bool loadPersistedState = false,
  DateTime Function()? clock,
}) {
  final fixedNow = DateTime.now();
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: ble,
    clock: clock ?? () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const <Duration>[Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  controller.encryptReady = true;
  controller.connected = true;
  controller.phase = AppPhase.ready;
  controller.activeDevice = ScannedDevice(
    id: _deviceId,
    name: 'Recorder $_deviceId',
    rssi: -50,
  );
  addTearDown(controller.dispose);
  return controller;
}

Future<int> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const <int>[0],
}) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytes received for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull, reason: 'live session must carry a take token');
  return token!;
}

Future<void> _stopFlow(RecorderController c, _FakeBle ble) async {
  if (c.recording) {
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
  }
  ble.emitFileDone();
  await _until(() => !c.realtimeState.active);
}

Future<RecordingReference> _currentRef(
  RecorderController c,
  int fileId,
) async {
  await _until(
    () =>
        c.currentRecordingReference != null &&
        c.currentRecordingReference!.fileId == fileId,
    reason: 'current session bound to $fileId',
  );
  return c.currentRecordingReference!;
}

Future<String> _exportPath(RecorderController c, int fileId) async {
  await _until(
    () => c.localPathsByFileId[fileId] != null,
    reason: 'local path for $fileId registered',
  );
  return c.localPathsByFileId[fileId]!;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
}

Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const <int>[],
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: Uint8List.fromList(payload),
);

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();

  bool connectedFlag = true;

  /// null means getDeviceInfo is never answered.
  bool? deviceInfoRecording = false;

  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('not connected');
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() {
          if (_closed) return;
          emitDeviceInfo(recording);
        });
      }
      return;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      final data = ByteData(2 + 8);
      data.setUint16(0, 0, Endian.little);
      Timer.run(() {
        if (_closed) return;
        _emit(
          _packet(
            RxCmd.transportTypeAlt,
            RxCmd.fileListId,
            payload: data.buffer.asUint8List(),
          ),
        );
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed) return;
        _emit(_packet(RxCmd.transportType, RxCmd.deleteId));
      });
      return;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0x11}) => _emit(
    _packet(
      RxCmd.transportType,
      RxCmd.fileSliceId,
      raw: _sliceRaw(seq, fill: fill),
    ),
  );

  void emitFileDone() =>
      _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitConnection(bool connected) {
    connectedFlag = connected;
    if (_closed || _connection.isClosed) return;
    _connection.add(connected);
  }
}

/// Scripted ASR service double: records calls and lets the test emit events.
class _FakeAsr extends AsrService {
  _FakeAsr() : super.forTesting();

  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  int startCalls = 0;
  int stopCalls = 0;
  int probeCalls = 0;
  final List<int> startTakeTokens = <int>[];
  final List<({int token, int fileId})> bindFileCalls =
      <({int token, int fileId})>[];
  final List<int> stopTakeTokens = <int>[];
  final List<bool> setEnabledCalls = <bool>[];
  AsrAvailability probeResult = const AsrAvailability.ok();
  @override
  AsrSettings settings = const AsrSettings();

  @override
  Future<AsrSettings> loadSettings() async => settings;

  @override
  Future<void> setEnabled(bool enabled) async {
    setEnabledCalls.add(enabled);
  }

  void emit(AsrEvent event) => _events.add(event);

  void setHealth(AsrServiceHealth value) => _health.value = value;

  @override
  Stream<AsrEvent> get events => _events.stream;

  @override
  ValueListenable<AsrServiceHealth> get health => _health;

  @override
  Future<AsrAvailability> probe() async {
    probeCalls++;
    if (probeResult.available) {
      if (_health.value == AsrServiceHealth.unknown) {
        _health.value = AsrServiceHealth.stopped;
      }
    } else {
      _health.value = AsrServiceHealth.unavailable;
    }
    return probeResult;
  }

  @override
  void start() => startCalls++;

  @override
  Future<void> stop({
    Duration grace = const Duration(milliseconds: 400),
  }) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) => startTakeTokens.add(takeToken);

  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));

  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);

  @override
  void pauseTake(int takeToken) {}

  @override
  void resumeTake(int takeToken) {}
}
