// Local engine live transcription: a truncated reply must surface as a partial
// result on partial events, the final event, stored metadata and the view.
//
// Service-level cases drive a real AsrService over a synthetic local engine
// stub, a loopback FakeAsrServer and a loopback FakePcmTap. Controller-level
// cases either reuse that chain or a scripted AsrService double to pin the
// resume-prefix, view-precedence, metadata and menu-bar snapshot rules.
//
// Offline: loopback port 0 sockets only, temporary directories only, synthetic
// audio only. Waits are bounded condition polls or direct stream waits.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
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
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;

const String _deviceId = 'DEV-ASR';

Uint8List _speechPcm({int milliseconds = 1000, int amplitude = 1000}) =>
    pcm16(milliseconds, amplitude: amplitude);

/// 500 ms of leading silence + 1 s of speech + 760 ms of trailing silence.
///
/// The local stream segmenter cuts at the natural pause, so every write
/// commits exactly one live segment and includes the 200 ms pre-roll.
Uint8List _naturalPausePcm() => Uint8List.fromList(<int>[
  ...pcm16(500),
  ..._speechPcm(),
  ...pcm16(760),
]);

/// [AsrHttpClient] that records each request's priority and exposes a future
/// that completes once a given send call has returned its response.
class _SendSpyHttpClient extends AsrHttpClient {
  _SendSpyHttpClient();

  final List<String> priorityLog = <String>[];
  final List<Completer<void>> _returned = <Completer<void>>[];

  /// Completes when the `index`-th (0-based) `send` returned its response.
  Future<void> returned(int index) {
    while (_returned.length <= index) {
      _returned.add(Completer<void>());
    }
    return _returned[index].future;
  }

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    final index = priorityLog.length;
    priorityLog.add(request.headers[AsrPriorityHeader.name] ?? '');
    try {
      return await super.send(
        request,
        timeout: timeout,
        inactivityTimeout: inactivityTimeout,
        abort: abort,
      );
    } finally {
      while (_returned.length <= index) {
        _returned.add(Completer<void>());
      }
      if (!_returned[index].isCompleted) _returned[index].complete();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP to FakeAsrServer (the widget-test binding replaces the
  // global HttpClient with a mock that never reaches a server).
  HttpOverrides.global = null;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_live_truncation_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_live_truncation_settings_',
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
      for (final file in exports.listSync().whereType<File>()) {
        await file.delete();
      }
    } else {
      await exports.create(recursive: true);
    }
    final transcripts = _testRoot.transcriptsFile;
    if (await transcripts.exists()) await transcripts.delete();
    final temporary = File('${transcripts.path}.tmp');
    if (await temporary.exists()) await temporary.delete();
  });

  group('local engine live replies', () {
    test(
      'truncated live segment marks later partial events and the final as partial',
      () async {
        final env = await LocalEngineHarness.boot();
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) {
          if (upload.index == 0) {
            return <String, Object?>{'text': 'first half', 'truncated': true};
          }
          return <String, Object?>{'text': 'second half'};
        };
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 101)
            .timeout(const Duration(seconds: 5));

        env.service.startTake(101, fileId: 1);
        await env.tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take ready',
        );

        await env.tap.write(_naturalPausePcm());
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          reason: 'first live segment uploaded',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 101 &&
                event.isPartial &&
                event.text == 'first half',
          ),
          reason: 'first partial surfaced',
        );
        final firstPartial = events.lastWhere(
          (event) =>
              event.takeToken == 101 &&
              event.isPartial &&
              event.text == 'first half',
        );
        expect(firstPartial.resultPartial, isTrue);

        await env.tap.write(_naturalPausePcm());
        await waitUntil(
          () => env.server.inferenceRequests == 2,
          reason: 'second live segment uploaded',
        );
        final merged = joinAsrText('first half', 'second half');
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 101 &&
                event.isPartial &&
                event.text == merged,
          ),
          reason: 'second partial merged both halves',
        );
        final secondPartial = events.lastWhere(
          (event) =>
              event.takeToken == 101 &&
              event.isPartial &&
              event.text == merged,
        );
        expect(
          secondPartial.resultPartial,
          isTrue,
          reason: 'the truncated mark is sticky for later segments',
        );

        env.service.stopTake(101);
        final finalEvent = await finalFuture;
        expect(finalEvent.text, merged);
        expect(finalEvent.resultPartial, isTrue);
        expect(finalEvent.segments, hasLength(2));
        expect(
          finalEvent.segments!.map((segment) => segment.text).toList(),
          <String>['first half', 'second half'],
        );
        expect(env.server.inferenceRequests, 2);
        expect(
          env.server.inferenceBatches.every(
            (upload) =>
                upload.headers['x-d3200-priority']?.first ==
                AsrPriorityHeader.live,
          ),
          isTrue,
        );
      },
    );

    test(
      'complete live segments stay unmarked with unchanged text and segments',
      () async {
        final env = await LocalEngineHarness.boot();
        addTearDown(env.dispose);
        env.server.transcriptionJson =
            (_) => <String, Object?>{'text': 'complete one'};
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 102)
            .timeout(const Duration(seconds: 5));

        env.service.startTake(102, fileId: 2);
        await env.tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take ready',
        );
        await env.tap.write(_naturalPausePcm());
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          reason: 'live segment uploaded',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 102 &&
                event.isPartial &&
                event.text == 'complete one',
          ),
          reason: 'complete partial surfaced',
        );
        final partial = events.lastWhere(
          (event) =>
              event.takeToken == 102 &&
              event.isPartial &&
              event.text == 'complete one',
        );
        expect(partial.resultPartial, isFalse);
        expect(partial.segments, hasLength(1));
        expect(partial.segments!.single.text, 'complete one');
        expect(partial.draftText, isNull);

        env.service.stopTake(102);
        final finalEvent = await finalFuture;
        expect(finalEvent.text, 'complete one');
        expect(finalEvent.resultPartial, isFalse);
        expect(finalEvent.segments, hasLength(1));
        final segment = finalEvent.segments!.single;
        expect(segment, partial.segments!.single);
        expect(segment.text, 'complete one');
        expect(segment.startMs, greaterThanOrEqualTo(0));
        expect(
          segment.endMs - segment.startMs,
          greaterThanOrEqualTo(1000),
          reason: 'the committed segment keeps its audio duration',
        );
        expect(env.server.inferenceRequests, 1);
      },
    );

    test(
      'truncated draft is dropped without surfacing or marking later segments',
      () async {
        final client = _SendSpyHttpClient();
        final env = await LocalEngineHarness.boot(httpClient: client);
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) {
          final priority = upload.headers['x-d3200-priority']?.first;
          if (priority == AsrPriorityHeader.draft) {
            return <String, Object?>{
              'text': 'draft-should-drop',
              'truncated': true,
            };
          }
          return <String, Object?>{'text': 'committed complete'};
        };
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 103)
            .timeout(const Duration(seconds: 5));
        final draftReturned = client.returned(0);

        env.service.startTake(103, fileId: 3);
        await env.tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take ready',
        );
        await env.tap.write(_speechPcm(milliseconds: 4000));
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          timeout: const Duration(seconds: 5),
          reason: 'draft upload arrives',
        );
        expect(client.priorityLog, <String>[AsrPriorityHeader.draft]);
        await draftReturned.timeout(const Duration(seconds: 5));
        // Barrier: the response has been handed back to the session. Pump the
        // event queue so its continuation (parse, drop) runs before asserting.
        await pumpEventQueue();
        expect(
          events.where((event) => event.isPartial),
          isEmpty,
          reason: 'a truncated draft is dropped, never surfaced unmarked',
        );

        await env.tap.write(pcm16(760));
        await waitUntil(
          () => env.server.inferenceRequests == 2,
          reason: 'committed live segment uploaded',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 103 &&
                event.isPartial &&
                event.text == 'committed complete',
          ),
          reason: 'committed segment surfaced',
        );
        final partial = events.lastWhere(
          (event) =>
              event.takeToken == 103 &&
              event.isPartial &&
              event.text == 'committed complete',
        );
        expect(
          partial.resultPartial,
          isFalse,
          reason: 'the draft reply must not arm the sticky truncated mark',
        );
        expect(partial.draftText, isNull);
        expect(
          events.any(
            (event) =>
                (event.text ?? '').contains('draft-should-drop') ||
                (event.draftText ?? '').contains('draft-should-drop'),
          ),
          isFalse,
        );
        expect(client.priorityLog, <String>[
          AsrPriorityHeader.draft,
          AsrPriorityHeader.live,
        ]);

        env.service.stopTake(103);
        final finalEvent = await finalFuture;
        expect(finalEvent.text, 'committed complete');
        expect(finalEvent.resultPartial, isFalse);
      },
    );

    test(
      'batch-mode inference chunk truncation marks partial events and the final',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final env = await LocalEngineHarness.boot(
          profile: plainInferenceTestProfile(server.baseUrl, chunkSeconds: 1),
          server: server,
        );
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) {
          switch (upload.index) {
            case 0:
              return <String, Object?>{'text': 'chunk one', 'truncated': true};
            case 1:
              return <String, Object?>{'text': 'chunk two'};
            default:
              return <String, Object?>{'text': ''};
          }
        };
        await env.service.loadSettings();
        final availability = await env.service.probe();
        expect(availability.available, isTrue);
        env.service.start();
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'batch service ready',
        );
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 201)
            .timeout(const Duration(seconds: 8));

        env.service.startTake(201, fileId: 1);
        await env.tap.waitForClients(1);
        await env.tap.write(_speechPcm(milliseconds: 400));
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          timeout: const Duration(seconds: 5),
          reason: 'first batch chunk uploaded',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 201 &&
                event.isPartial &&
                event.text == 'chunk one',
          ),
          reason: 'first chunk partial surfaced',
        );
        final firstPartial = events.lastWhere(
          (event) =>
              event.takeToken == 201 &&
              event.isPartial &&
              event.text == 'chunk one',
        );
        expect(firstPartial.resultPartial, isTrue);

        await env.tap.write(_speechPcm(milliseconds: 400));
        env.service.stopTake(201);
        final finalEvent = await finalFuture;
        final merged = joinAsrText('chunk one', 'chunk two');
        expect(finalEvent.text, merged);
        expect(finalEvent.resultPartial, isTrue);
        final laterPartial = events.lastWhere(
          (event) => event.takeToken == 201 && event.isPartial,
        );
        expect(laterPartial.text, merged);
        expect(
          laterPartial.resultPartial,
          isTrue,
          reason: 'a truncated batch chunk stays marked for later chunks',
        );

        // Control: a fresh take whose chunk replies are complete stays unmarked.
        final completedBefore = env.server.inferenceRequests;
        env.server.transcriptionJson = (upload) {
          if (upload.index == completedBefore) {
            return <String, Object?>{'text': 'complete chunk'};
          }
          return <String, Object?>{'text': ''};
        };
        final secondFinal = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 202)
            .timeout(const Duration(seconds: 8));
        env.service.startTake(202, fileId: 2);
        await env.tap.waitForClients(1);
        await env.tap.write(_speechPcm(milliseconds: 400));
        await waitUntil(
          () => env.server.inferenceRequests > completedBefore,
          timeout: const Duration(seconds: 5),
          reason: 'control chunk uploaded',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 202 &&
                event.isPartial &&
                event.text == 'complete chunk',
          ),
          reason: 'control partial surfaced',
        );
        expect(
          events
              .where((event) => event.takeToken == 202 && event.isPartial)
              .every((event) => event.resultPartial == false),
          isTrue,
        );
        env.service.stopTake(202);
        final controlFinal = await secondFinal;
        expect(controlFinal.text, 'complete chunk');
        expect(controlFinal.resultPartial, isFalse);
      },
    );
  });

  group('controller live marks', () {
    test(
      'complete segment then empty truncated segment marks metadata and view partial',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final env = await LocalEngineHarness.boot();
        addTearDown(env.dispose);
        final c = _controller(ble, store, env.service);
        final fileId = _newFileId();

        env.server.transcriptionJson = (upload) {
          if (upload.index == 0) {
            return <String, Object?>{'text': 'first-complete'};
          }
          return <String, Object?>{'text': '', 'truncated': true};
        };
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
        final ref = await _currentRef(c, fileId);
        await env.tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take ready',
        );

        await env.tap.write(_naturalPausePcm());
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          reason: 'first segment uploaded',
        );
        await waitUntil(
          () => c.recordingView(ref).text == 'first-complete',
          reason: 'first segment shown live',
        );
        expect(c.recordingView(ref).partial, isFalse);

        await env.tap.write(_naturalPausePcm());
        await waitUntil(
          () => env.server.inferenceRequests == 2,
          reason: 'second segment uploaded',
        );
        await waitUntil(
          () => c.recordingView(ref).partial,
          reason: 'empty truncated segment marks the live view partial',
        );
        expect(c.recordingView(ref).text, 'first-complete');
        final flagPartials = events
            .where(
              (event) =>
                  event.takeToken == token &&
                  event.isPartial &&
                  event.resultPartial &&
                  event.text == 'first-complete',
            )
            .toList();
        expect(
          flagPartials,
          hasLength(1),
          reason: 'the partial flag change emits a new changed preview once',
        );

        await _stopFlow(c, ble);
        await _until(
          () => c.transcriptsByFileId[fileId] == 'first-complete',
          reason: 'final with the committed text stored',
        );
        final finalEvent = events.firstWhere(
          (event) => event.isFinal && event.takeToken == token,
        );
        expect(finalEvent.resultPartial, isTrue);
        expect(finalEvent.text, 'first-complete');
        expect(finalEvent.segments, hasLength(1));
        expect(finalEvent.segments!.single.text, 'first-complete');
        expect(c.recordingView(ref).text, 'first-complete');
        expect(c.recordingView(ref).partial, isTrue);
        expect(c.recordingView(ref).segments, hasLength(1));
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], 'first-complete');
        expect(persisted.metadata['file:$fileId']?.partial, isTrue);
      },
    );

    test(
      'final resultPartial stores partial metadata and view partial',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
        final ref = await _currentRef(c, fileId);
        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'partial final',
            resultPartial: true,
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == 'partial final');
        expect(c.recordingView(ref).text, 'partial final');
        expect(c.recordingView(ref).partial, isTrue);
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.metadata['file:$fileId']?.partial, isTrue);

        // Control: a complete final stays unmarked.
        await _until(() => c.canStartRecording, reason: 'first take finished');
        final fileId2 = _newFileId();
        final token2 = await _beginAppTake(
          c,
          ble,
          fileId: fileId2,
          sequences: [0],
        );
        final ref2 = await _currentRef(c, fileId2);
        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token2,
            fileId: fileId2,
            text: 'complete final',
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId2] == 'complete final');
        expect(c.recordingView(ref2).text, 'complete final');
        expect(c.recordingView(ref2).partial, isFalse);
        await TranscriptStore.debugDrainPendingWrites();
        final persisted2 = await TranscriptStore.load();
        expect(persisted2.metadata['file:$fileId2']?.partial, isFalse);
      },
    );

    test(
      'preserved transcript committed before stop is stored as partial',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'preserved snapshot',
          ),
        );
        await _until(() => c.recordingView(ref).text == 'preserved snapshot');
        expect(c.recordingView(ref).partial, isFalse);

        for (var seq = 1; seq < 20; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 20 * 160);
        await c.setAsrEnabled(false);

        expect(c.transcriptsByFileId[fileId], 'preserved snapshot');
        expect(c.transcriptsByPath[path], 'preserved snapshot');
        expect(c.recordingView(ref).text, 'preserved snapshot');
        expect(
          c.recordingView(ref).partial,
          isTrue,
          reason: 'the unfinished preserved snapshot is marked partial',
        );
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], 'preserved snapshot');
        expect(persisted.metadata['file:$fileId']?.partial, isTrue);
        await _stopFlow(c, ble);
      },
    );

    test(
      'resume prefix keeps partial metadata when the first final was partial',
      () async {
        final store = _newStore();
        await store.load();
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
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'first half',
            resultPartial: true,
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == 'first half');
        expect(c.recordingView(ref).partial, isTrue);

        for (var seq = 2; seq < 100; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 100 * 160);
        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);
        expect(
          asr.startTakeTokens.where((t) => t == token),
          hasLength(2),
          reason: 're-enabling mid-take restarts the session for the same token',
        );

        final merged = joinAsrText('first half', 'second half');
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.recordingView(ref).text == merged);
        expect(
          c.recordingView(ref).partial,
          isTrue,
          reason: 'the stored partial flag arms the resume prefix mark',
        );

        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == merged);
        expect(c.recordingView(ref).text, merged);
        expect(
          c.recordingView(ref).partial,
          isTrue,
          reason: 'the merged final inherits the partial prefix mark',
        );
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], merged);
        expect(persisted.metadata['file:$fileId']?.partial, isTrue);
      },
    );

    test(
      'resume prefix stays unmarked when the first final was complete',
      () async {
        final store = _newStore();
        await store.load();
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
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'first half',
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == 'first half');
        expect(c.recordingView(ref).partial, isFalse);

        for (var seq = 2; seq < 100; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 100 * 160);
        await c.setAsrEnabled(false);
        await c.setAsrEnabled(true);
        expect(asr.startTakeTokens.where((t) => t == token), hasLength(2));

        final merged = joinAsrText('first half', 'second half');
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.recordingView(ref).text == merged);
        expect(c.recordingView(ref).partial, isFalse);

        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == merged);
        expect(c.recordingView(ref).partial, isFalse);
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.metadata['file:$fileId']?.partial, isFalse);
      },
    );

    test(
      'resume prefix from an untruncated preserved transcript is not partial',
      () async {
        final store = _newStore();
        await store.load();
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
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'first half',
          ),
        );
        await _until(() => c.recordingView(ref).text == 'first half');

        for (var seq = 2; seq < 100; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 100 * 160);
        await c.setAsrEnabled(false);
        expect(c.transcriptsByFileId[fileId], 'first half');
        expect(
          c.recordingView(ref).partial,
          isTrue,
          reason: 'the unfinished preserved snapshot is marked partial',
        );

        await c.setAsrEnabled(true);
        expect(asr.startTakeTokens.where((t) => t == token), hasLength(2));
        final merged = joinAsrText('first half', 'second half');
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.recordingView(ref).text == merged);
        expect(
          c.recordingView(ref).partial,
          isFalse,
          reason: 'the preserved snapshot mark is not truncated',
        );

        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'second half',
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == merged);
        expect(
          c.recordingView(ref).partial,
          isFalse,
          reason: 'the final replaces the unfinished snapshot mark',
        );
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.metadata['file:$fileId']?.partial, isFalse);
      },
    );

    test(
      'view partial prefers stored partial metadata over a complete preserved transcript',
      () async {
        final fileId = _newFileId();
        final path = writeWavOnly(_testRoot.exportsDir, fileId, frames: 2);
        await _seedStoredTranscript(
          path: path,
          fileId: fileId,
          text: 'stored complete',
          partial: true,
        );
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr, loadPersistedState: true);
        await c.transcriptsReady;
        await c.setAsrEnabled(true);

        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue);
        await _until(
          () => asr.startTakeTokens.isNotEmpty,
          reason: 'take started before the file id binds',
        );
        final token = asr.startTakeTokens.single;
        final sessionRef = c.currentRecordingReference!;
        expect(sessionRef.fileId, isNull);
        asr.emit(
          AsrEvent(type: 'partial', takeToken: token, text: 'preserved half'),
        );
        await _until(() => c.recordingView(sessionRef).text == 'preserved half');
        await c.setAsrEnabled(false);

        final view = c.recordingView(
          RecordingReference(
            sessionId: sessionRef.sessionId,
            fileId: fileId,
            path: path,
          ),
        );
        expect(
          view.text,
          'stored complete',
          reason: 'stored text wins over the preserved snapshot',
        );
        expect(
          view.partial,
          isTrue,
          reason: 'stored partial metadata wins over a complete preserved snapshot',
        );
        await _stopFlow(c, ble);
      },
    );

    test(
      'view partial ignores a partial preserved transcript when stored is complete',
      () async {
        final fileId = _newFileId();
        final path = writeWavOnly(_testRoot.exportsDir, fileId, frames: 2);
        await _seedStoredTranscript(
          path: path,
          fileId: fileId,
          text: 'stored complete',
          writeMetadata: false,
        );
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr, loadPersistedState: true);
        await c.transcriptsReady;
        await c.setAsrEnabled(true);

        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue);
        await _until(
          () => asr.startTakeTokens.isNotEmpty,
          reason: 'take started before the file id binds',
        );
        final token = asr.startTakeTokens.single;
        final sessionRef = c.currentRecordingReference!;
        expect(sessionRef.fileId, isNull);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            text: 'preserved half',
            resultPartial: true,
          ),
        );
        await _until(() => c.recordingView(sessionRef).text == 'preserved half');
        expect(c.recordingView(sessionRef).partial, isTrue);
        await c.setAsrEnabled(false);

        final view = c.recordingView(
          RecordingReference(
            sessionId: sessionRef.sessionId,
            fileId: fileId,
            path: path,
          ),
        );
        expect(view.text, 'stored complete');
        expect(
          view.partial,
          isFalse,
          reason: 'stored complete text ignores the preserved partial mark',
        );
        await _stopFlow(c, ble);
      },
    );

    test(
      'view partial is false for a stale stored transcript',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final tokenA = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0],
        );
        final refA = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: tokenA,
            fileId: fileId,
            text: 'older take transcript',
            resultPartial: true,
          ),
        );
        await _until(
          () => c.transcriptsByFileId[fileId] == 'older take transcript',
        );
        expect(c.recordingView(refA).partial, isTrue);
        await _stopFlow(c, ble);
        await _until(() => c.canStartRecording, reason: 'first take finished');

        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue);
        await _until(
          () => asr.startTakeTokens.length >= 2,
          reason: 'second take started before the file id binds',
        );
        final tokenB = asr.startTakeTokens.last;
        expect(tokenB, isNot(tokenA));
        final sessionRefB = c.currentRecordingReference!;
        expect(sessionRefB.fileId, isNull);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: tokenB,
            text: 'newer take partial',
            resultPartial: true,
          ),
        );
        await _until(
          () => c.recordingView(sessionRefB).text == 'newer take partial',
        );
        expect(c.recordingView(sessionRefB).partial, isTrue);
        await c.setAsrEnabled(false);

        final view = c.recordingView(
          RecordingReference(
            sessionId: sessionRefB.sessionId,
            fileId: fileId,
            path: path,
          ),
        );
        expect(
          view.text,
          '',
          reason: 'a stale stored transcript hides behind a newer take token',
        );
        expect(
          view.partial,
          isFalse,
          reason: 'a stale stored transcript does not drive the partial mark',
        );
        await _stopFlow(c, ble);
      },
    );

    test(
      'live partial mark resets on a fresh take token without truncation',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        final fileIdA = _newFileId();

        await c.setAsrEnabled(true);
        final tokenA = await _beginAppTake(
          c,
          ble,
          fileId: fileIdA,
          sequences: [0],
        );
        final refA = await _currentRef(c, fileIdA);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: tokenA,
            fileId: fileIdA,
            text: 'truncated draft',
            resultPartial: true,
          ),
        );
        await _until(() => c.recordingView(refA).text == 'truncated draft');
        expect(c.recordingView(refA).partial, isTrue);
        await _stopFlow(c, ble);
        await _until(() => c.canStartRecording, reason: 'first take finished');

        final fileIdB = _newFileId();
        final tokenB = await _beginAppTake(
          c,
          ble,
          fileId: fileIdB,
          sequences: [0],
        );
        expect(tokenB, isNot(tokenA));
        final refB = await _currentRef(c, fileIdB);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: tokenB,
            fileId: fileIdB,
            text: 'fresh draft',
          ),
        );
        await _until(() => c.recordingView(refB).text == 'fresh draft');
        expect(
          c.recordingView(refB).partial,
          isFalse,
          reason: 'a fresh token without truncation is not marked',
        );
        await _stopFlow(c, ble);
      },
    );

    test(
      'partial live events leave the 25-key snapshot and status message unchanged',
      () async {
        final store = _newStore();
        await store.load();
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
        final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();
        final statusBefore = c.statusMessage;
        expect(snapshotBefore.keys, hasLength(25));

        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: 'truncated draft',
            resultPartial: true,
          ),
        );
        await _until(() => c.recordingView(ref).text == 'truncated draft');
        expect(c.recordingView(ref).partial, isTrue);
        final snapshotDuring = MenuBarSnapshot.fromController(c).toJson();
        expect(snapshotDuring.keys, hasLength(25));
        expect(
          snapshotDuring,
          snapshotBefore,
          reason: 'a partial live result never leaks into the menu bar snapshot',
        );
        expect(
          c.statusMessage,
          statusBefore,
          reason: 'statusMessage is shared with the menu bar and stays untouched',
        );

        await _stopFlow(c, ble);
        final statusAfterStop = c.statusMessage;
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: 'truncated final',
            resultPartial: true,
          ),
        );
        await _until(() => c.transcriptsByFileId[fileId] == 'truncated final');
        expect(c.recordingView(ref).partial, isTrue);
        final snapshotAfterFinal = MenuBarSnapshot.fromController(c).toJson();
        expect(snapshotAfterFinal.keys, hasLength(25));
        expect(
          snapshotAfterFinal.keys.toSet(),
          snapshotBefore.keys.toSet(),
          reason: 'the frozen 25-key contract keeps the same keys',
        );
        expect(
          c.statusMessage,
          statusAfterStop,
          reason: 'a partial final does not write statusMessage',
        );
      },
    );
  });
}

// Support helpers.

Future<void> _seedStoredTranscript({
  required String path,
  required int fileId,
  required String text,
  bool partial = false,
  bool writeMetadata = true,
}) async {
  await TranscriptStore.save(
    byPath: <String, String>{path: text},
    byFileId: <int, String>{fileId: text},
    aliasesByPath: const <String, Map<String, String>>{},
    aliasesByFileId: const <int, Map<String, String>>{},
    metadata: writeMetadata
        ? <String, TranscriptMetadata>{
            'file:$fileId': TranscriptMetadata(
              sourceLanguage: 'zh',
              revision: 1,
              partial: partial,
            ),
          }
        : const <String, TranscriptMetadata>{},
  );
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
