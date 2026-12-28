// Offline transcription through a plain inference profile must parse the
// structured reply: truncation marks the result partial and commit-time
// protection keeps an existing complete transcript.
//
// Offline: loopback port 0 sockets and temporary directories only.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/local_engine_stub.dart';

late AppTestRoot _root;

final _zh = lookupAppLocalizations(const Locale('zh'));

class _NoopBle extends FakeBleServiceBase {
  _NoopBle() : super(connectedFlag: false);

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

RecorderController _controller(
  LocalEngineHarness env, {
  bool loadPersistedState = false,
}) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: loadPersistedState,
    asrService: env.service,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(c.dispose);
  return c;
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

Future<void> _writeWav(String path, {int dataBytes = 32000}) async {
  await File(path).writeAsBytes(<int>[
    ..._wavHeader(16000, dataBytes),
    ...List<int>.filled(dataBytes, 0),
  ], flush: true);
}

Future<void> _seedComplete({
  required String path,
  required int fileId,
  required String text,
}) async {
  final json = <String, Object?>{
    'version': 2,
    'byPath': <String, Object?>{path: text},
    'byFileId': <String, Object?>{'$fileId': text},
    'aliasesByPath': <String, Object?>{},
    'aliasesByFileId': <String, Object?>{},
    'metadata': <String, Object?>{
      'file:$fileId': <String, Object?>{
        'provider': 'inference',
        'sourceLanguage': 'zh',
        'revision': 3,
      },
    },
    'translations': <String, Object?>{
      'file:$fileId': <String, Object?>{
        'text': 'existing translation',
        'sourceLanguage': 'zh',
        'targetLanguage': 'en',
        'provider': 'apple',
        'sourceRevision': 3,
      },
    },
    'segmentsByFileId': <String, Object?>{
      '$fileId': <Object?>[
        <String, Object?>{'startMs': 0, 'endMs': 1000, 'text': 'old seg'},
      ],
    },
  };
  await _root.transcriptsFile.writeAsString(jsonEncode(json), flush: true);
}

Future<LocalEngineHarness> _bootPlain({int? chunkSeconds}) async {
  final server = await FakeAsrServer.start();
  final env = await LocalEngineHarness.boot(
    profile: chunkSeconds == null
        ? plainInferenceTestProfile(server.baseUrl)
        : plainInferenceTestProfile(server.baseUrl, chunkSeconds: chunkSeconds),
    server: server,
  );
  addTearDown(env.dispose);
  return env;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP to FakeAsrServer (the widget-test binding replaces the
  // global HttpClient with a mock that never reaches a server).
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_plain_inference_offline_');
  });
  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    await TranscriptStore.debugDrainPendingWrites();
    if (_root.transcriptsFile.existsSync()) {
      _root.transcriptsFile.deleteSync();
    }
    final tmp = File('${_root.transcriptsFile.path}.tmp');
    if (tmp.existsSync()) tmp.deleteSync();
    if (_root.exportsDir.existsSync()) {
      for (final e in _root.exportsDir.listSync()) {
        if (e is File) e.deleteSync();
      }
    } else {
      _root.exportsDir.createSync(recursive: true);
    }
  });

  test(
    'plain inference offline truncated re-transcription keeps an existing complete transcript',
    () async {
      final env = await _bootPlain();
      env.server.transcriptionJson = (_) => <String, Object?>{
        'text': 'plain truncated new',
        'truncated': true,
        'notice': 'output-truncated',
      };
      const id = 9501;
      final path = p.join(_root.exportsDir.path, '$id.wav');
      await _writeWav(path);
      await _seedComplete(path: path, fileId: id, text: 'existing complete');
      final c = _controller(env, loadPersistedState: true);
      await c.loadAsrProfiles();
      await c.transcriptsReady;

      final outcome = await c.transcribeLocalExport(path);
      await TranscriptStore.debugDrainPendingWrites();
      final stored = await TranscriptStore.load();

      expect(outcome.status, LocalTranscriptionStatus.keptExisting);
      expect(outcome.partial, isTrue);
      expect(outcome.text, '');
      expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
      expect(outcome.notice, isNotNull);
      expect(outcome.notice, isNotEmpty);
      expect(outcome.notice, _zh.settingsAsrLocalTruncatedNotice);
      expect(outcome.message, endsWith(outcome.notice!));
      expect(outcome.message, contains('\n'));
      expect(c.transcriptForPath(path), 'existing complete');
      expect(c.transcriptForFileId(id), 'existing complete');
      final view = c.recordingView(
        RecordingReference(fileId: id, path: path),
      );
      expect(view.text, 'existing complete');
      expect(view.partial, isFalse);
      expect(view.translation?.text, 'existing translation');
      expect(stored.byPath[path], 'existing complete');
      expect(stored.byFileId[id], 'existing complete');
      expect(stored.metadata['file:$id']?.revision, 3);
      expect(stored.metadata['file:$id']?.partial, isFalse);
      expect(stored.translations['file:$id']?.text, 'existing translation');
      expect(stored.segmentsByFileId[id], hasLength(1));
      expect(stored.segmentsByFileId[id]!.single.text, 'old seg');
      expect(env.server.openAiTranscriptionRequests, 0);
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'plain inference offline truncated reply without an existing transcript is stored partial',
    () async {
      final env = await _bootPlain();
      env.server.transcriptionJson = (_) => <String, Object?>{
        'text': 'plain truncated fresh',
        'truncated': true,
      };
      const id = 9502;
      final path = p.join(_root.exportsDir.path, '$id.wav');
      await _writeWav(path);
      final c = _controller(env);
      await c.loadAsrProfiles();

      final outcome = await c.transcribeLocalExport(path);
      await TranscriptStore.debugDrainPendingWrites();
      final stored = await TranscriptStore.load();

      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(outcome.partial, isTrue);
      expect(outcome.text, 'plain truncated fresh');
      expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
      expect(outcome.notice, _zh.settingsAsrLocalTruncatedNotice);
      expect(c.transcriptForPath(path), 'plain truncated fresh');
      expect(c.transcriptForFileId(id), 'plain truncated fresh');
      final view = c.recordingView(
        RecordingReference(fileId: id, path: path),
      );
      expect(view.partial, isTrue);
      expect(stored.byPath[path], 'plain truncated fresh');
      expect(stored.byFileId[id], 'plain truncated fresh');
      expect(stored.metadata['file:$id']?.revision, 0);
      expect(stored.metadata['file:$id']?.partial, isTrue);
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'plain inference offline empty truncated reply keeps an existing complete transcript',
    () async {
      final env = await _bootPlain();
      env.server.transcriptionJson = (_) => <String, Object?>{
        'text': '   ',
        'truncated': true,
      };
      const id = 9503;
      final path = p.join(_root.exportsDir.path, '$id.wav');
      await _writeWav(path);
      await _seedComplete(path: path, fileId: id, text: 'existing complete');
      final c = _controller(env, loadPersistedState: true);
      await c.loadAsrProfiles();
      await c.transcriptsReady;

      final outcome = await c.transcribeLocalExport(path);
      await TranscriptStore.debugDrainPendingWrites();
      final stored = await TranscriptStore.load();

      expect(outcome.status, LocalTranscriptionStatus.keptExisting);
      expect(outcome.partial, isTrue);
      expect(outcome.text, '');
      expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
      expect(outcome.notice, isNotNull);
      expect(outcome.notice, isNotEmpty);
      expect(outcome.message, endsWith(outcome.notice!));
      expect(c.transcriptForPath(path), 'existing complete');
      expect(c.transcriptForFileId(id), 'existing complete');
      expect(stored.byPath[path], 'existing complete');
      expect(stored.byFileId[id], 'existing complete');
      expect(stored.metadata['file:$id']?.revision, 3);
      expect(stored.metadata['file:$id']?.partial, isFalse);
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'plain inference offline batch overwrite counts a kept existing transcript',
    () async {
      final env = await _bootPlain();
      env.server.transcriptionJson = (_) => <String, Object?>{
        'text': 'plain truncated batch',
        'truncated': true,
      };
      const id = 9504;
      final path = p.join(_root.exportsDir.path, '$id.wav');
      await _writeWav(path);
      await _seedComplete(path: path, fileId: id, text: 'existing complete');
      final c = _controller(env, loadPersistedState: true);
      await c.loadAsrProfiles();
      await c.transcriptsReady;
      c.exportedPaths = <String>[path];
      c.localPathsByFileId[id] = path;

      final batch = await c.transcribeLocalExports(
        <String>[path],
        overwriteExisting: true,
      );
      await TranscriptStore.debugDrainPendingWrites();
      final stored = await TranscriptStore.load();

      expect(batch.keptExisting, 1);
      expect(batch.transcribed, 0);
      expect(batch.skipped, 0);
      expect(batch.failed, isEmpty);
      expect(batch.remainingPaths, isEmpty);
      expect(batch.cancelled, isFalse);
      expect(batch.partialNoticeCount, 1);
      expect(batch.firstNotice, isNotNull);
      expect(batch.firstNotice, isNotEmpty);
      expect(batch.firstNotice, _zh.settingsAsrLocalTruncatedNotice);
      expect(c.transcriptForPath(path), 'existing complete');
      expect(c.transcriptForFileId(id), 'existing complete');
      expect(stored.byPath[path], 'existing complete');
      expect(stored.byFileId[id], 'existing complete');
      expect(stored.metadata['file:$id']?.revision, 3);
      expect(stored.metadata['file:$id']?.partial, isFalse);
      expect(stored.segmentsByFileId[id], hasLength(1));
      expect(env.server.inferenceRequests, 1);
    },
  );

  test(
    'plain inference offline reply keeps timestamped segments with chunk offsets',
    () async {
      final env = await _bootPlain(chunkSeconds: 1);
      env.server.transcriptionJson = (upload) => <String, Object?>{
        'text': 'part ${upload.index}',
        'segments': <Object?>[
          <String, Object?>{
            'start_ms': 100 * (upload.index + 1),
            'end_ms': 400 * (upload.index + 1),
            'text': 'seg ${upload.index}',
          },
        ],
        'truncated': upload.index == 1,
      };
      const id = 9505;
      final path = p.join(_root.exportsDir.path, '$id.wav');
      await _writeWav(path, dataBytes: 80000);
      final c = _controller(env);
      await c.loadAsrProfiles();

      final outcome = await c.transcribeLocalExport(path);
      await TranscriptStore.debugDrainPendingWrites();
      final stored = await TranscriptStore.load();

      expect(env.server.inferenceRequests, 3);
      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(outcome.partial, isTrue);
      expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
      expect(outcome.text, 'part 0 part 1 part 2');
      final segments = c.transcriptSegmentsByFileId[id];
      expect(segments, isNotNull);
      expect(
        segments,
        <TranscriptSegment>[
          TranscriptSegment(startMs: 100, endMs: 400, text: 'seg 0'),
          TranscriptSegment(startMs: 1200, endMs: 1800, text: 'seg 1'),
          TranscriptSegment(startMs: 2300, endMs: 3200, text: 'seg 2'),
        ],
      );
      expect(stored.segmentsByFileId[id], hasLength(3));
    },
  );
}
