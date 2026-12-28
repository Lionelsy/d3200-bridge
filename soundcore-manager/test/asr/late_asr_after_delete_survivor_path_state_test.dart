// A keep-id delete of a non-preferred same-id export must keep the surviving
// preferred path's own transcript state. An offline transcription of the
// deleted sibling writes the deleted recording's text into the shared file-id
// index; the delete must drop that text from both indexes without also
// removing the survivor's path-keyed transcript, segments and aliases. Covers
// the offline result committed before the delete (red) and one committed
// while the delete's unlink is held (control), plus an empty-survivor control.
// The recording id survives the delete, so its speaker aliases survive too,
// and a rename on the survivor path during the delete window is kept.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late File _journalFile;

const String _deviceId = 'DEV-PROBE';

const AsrSettings _offlineSettings = AsrSettings(
  baseUrl: 'http://127.0.0.1:9',
  apiKeyRef: AsrSettings.apiKeyRefKeychain,
  chunkSeconds: 1,
  timeoutMs: 7000,
  model: 'test-model',
  language: 'zh',
);


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('late_asr_survivor_offline_');
    Directory(p.dirname(_root.settingsFile.path)).createSync(recursive: true);
    _journalFile = File(
      p.join(_root.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    if (_journalFile.existsSync()) _journalFile.deleteSync();
    if (_root.exportsDir.existsSync()) _root.exportsDir.deleteSync(recursive: true);
    if (_root.transcriptsFile.existsSync()) _root.transcriptsFile.deleteSync();
  });

  test(
    'keep-id delete keeps the preferred survivor path-keyed transcript after an offline transcription of the deleted sibling',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final survivor = p.join(_root.exportsDir.path, '$id.opus');
      final deletedPath = p.join(_root.exportsDir.path, '${id}_old.wav');
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      await File(survivor)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      await File(deletedPath).writeAsBytes(wavBytes, flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, survivor, 7);
      _recordWav(provenance, deletedPath, wavBytes.length, 3);
      _seedSurvivorTranscripts(
        id: id,
        survivorPath: survivor,
        text: 'survivor transcript',
      );
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => 'deleted_path_offline_text',
      );
      final asr = _HybridAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: RecordingSecretStore(initial: 'sk-test'),
        httpClient: http,
      )..setHealth(AsrServiceHealth.ready);
      addTearDown(asr.dispose);
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.loadAsrSettings();
      c.exportedPaths = <String>[survivor, deletedPath];
      c.localPathsByFileId[id] = survivor;
      await c.setAsrEnabled(true);
      expect(c.localPathsByFileId[id], survivor);
      expect(c.transcriptsByPath[survivor], 'survivor transcript');
      expect(c.transcriptsByFileId[id], 'survivor transcript');

      final outcome = await c.transcribeLocalExport(deletedPath);
      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(c.transcriptsByFileId[id], 'deleted_path_offline_text');
      expect(c.transcriptsByPath[deletedPath], 'deleted_path_offline_text');
      expect(c.transcriptsByPath[survivor], 'survivor transcript');
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        'survivor transcript',
      );

      final result = await c.deleteLocalExports(<String>[deletedPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(deletedPath).existsSync(), isFalse);
      expect(File(survivor).existsSync(), isTrue);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      // The deleted path's offline text must be gone from both indexes.
      expect(c.transcriptsByFileId[id], isNull);
      expect(disk.byFileId[id], isNull);
      expect(c.transcriptsByPath[deletedPath], isNull);
      expect(disk.byPath.containsKey(deletedPath), isFalse);
      expect(disk.metadata.containsKey('file:$id'), isFalse);
      // The surviving recording's own path-keyed state must be kept.
      expect(
        c.transcriptsByPath[survivor],
        'survivor transcript',
        reason: 'survivor path-keyed text must survive the sibling delete',
      );
      expect(
        c.transcriptSegmentsByPath[survivor]?.length,
        1,
        reason: 'survivor path-keyed segments must survive the sibling delete',
      );
      expect(
        c.speakerAliasesByPath[survivor],
        <String, String>{'1': 'Alice'},
        reason: 'survivor path-keyed aliases must survive the sibling delete',
      );
      expect(disk.byPath[survivor], 'survivor transcript');
      expect(disk.segmentsByPath[survivor]?.length, 1);
      expect(disk.aliasesByPath[survivor], <String, String>{'1': 'Alice'});
      expect(disk.metadata['path:$survivor']?.revision, 3);
      expect(
        disk.translations['path:$survivor']?.text,
        'survivor translation',
      );
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        'survivor transcript',
        reason: 'the survivor view must keep its transcript',
      );
    },
  );

  test(
    'keep-id delete keeps the preferred survivor path-keyed transcript after an in-window offline transcription of the deleted sibling',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final survivor = p.join(_root.exportsDir.path, '$id.opus');
      final deletedPath = p.join(_root.exportsDir.path, '${id}_old.wav');
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      await File(survivor)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      await File(deletedPath).writeAsBytes(wavBytes, flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, survivor, 7);
      _recordWav(provenance, deletedPath, wavBytes.length, 3);
      _seedSurvivorTranscripts(
        id: id,
        survivorPath: survivor,
        text: 'survivor transcript',
      );
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => 'window_deleted_offline',
      );
      final asr = _HybridAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: RecordingSecretStore(initial: 'sk-test'),
        httpClient: http,
      )..setHealth(AsrServiceHealth.ready);
      addTearDown(asr.dispose);
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.loadAsrSettings();
      c.exportedPaths = <String>[survivor, deletedPath];
      c.localPathsByFileId[id] = survivor;
      await c.setAsrEnabled(true);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != deletedPath) return;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      addTearDown(() {
        RecorderController.debugDeleteBeforeUnlinkGate = null;
        if (!release.isCompleted) release.complete();
      });

      final pending = c.deleteLocalExports(<String>[deletedPath]);
      await entered.future;
      final offlineFuture = c.transcribeLocalExport(deletedPath);
      await _until(
        () => c.transcriptsByFileId[id] == 'window_deleted_offline',
        reason: 'offline commit stored while unlink is held',
      );
      final offlineOutcome = await offlineFuture;
      expect(offlineOutcome.status, LocalTranscriptionStatus.done);

      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      expect(c.transcriptsByFileId[id], 'survivor transcript');
      expect(disk.byFileId[id], 'survivor transcript');
      expect(c.transcriptsByPath[deletedPath], isNull);
      expect(disk.byPath.containsKey(deletedPath), isFalse);
      expect(c.transcriptsByPath[survivor], 'survivor transcript');
      expect(disk.byPath[survivor], 'survivor transcript');
      expect(disk.segmentsByPath[survivor]?.length, 1);
      expect(disk.aliasesByPath[survivor], <String, String>{'1': 'Alice'});
      expect(disk.metadata['path:$survivor']?.revision, 3);
      expect(
        disk.translations['path:$survivor']?.text,
        'survivor translation',
      );
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        'survivor transcript',
      );
    },
  );

  test(
    'keep-id delete with no seeded survivor transcript leaves both indexes empty for an offline-transcribed sibling',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final survivor = p.join(_root.exportsDir.path, '$id.opus');
      final deletedPath = p.join(_root.exportsDir.path, '${id}_old.wav');
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      await File(survivor)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      await File(deletedPath).writeAsBytes(wavBytes, flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, survivor, 7);
      _recordWav(provenance, deletedPath, wavBytes.length, 3);
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => 'deleted_path_offline_text',
      );
      final asr = _HybridAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: RecordingSecretStore(initial: 'sk-test'),
        httpClient: http,
      )..setHealth(AsrServiceHealth.ready);
      addTearDown(asr.dispose);
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.loadAsrSettings();
      c.exportedPaths = <String>[survivor, deletedPath];
      c.localPathsByFileId[id] = survivor;
      await c.setAsrEnabled(true);

      final outcome = await c.transcribeLocalExport(deletedPath);
      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(c.transcriptsByFileId[id], 'deleted_path_offline_text');

      final result = await c.deleteLocalExports(<String>[deletedPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      expect(c.transcriptsByFileId[id], isNull);
      expect(disk.byFileId[id], isNull);
      expect(c.transcriptsByPath[deletedPath], isNull);
      expect(disk.byPath.containsKey(deletedPath), isFalse);
      expect(c.transcriptsByPath.containsKey(survivor), isFalse);
      expect(disk.byPath.containsKey(survivor), isFalse);
      expect(disk.metadata.containsKey('file:$id'), isFalse);
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        isEmpty,
      );
    },
  );

  test(
    'keep-id delete keeps the surviving id-keyed speaker aliases after an offline transcription of the deleted sibling',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final survivor = p.join(_root.exportsDir.path, '$id.opus');
      final deletedPath = p.join(_root.exportsDir.path, '${id}_old.wav');
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      await File(survivor)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      await File(deletedPath).writeAsBytes(wavBytes, flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, survivor, 7);
      _recordWav(provenance, deletedPath, wavBytes.length, 3);
      final speakerText = '${_speakerPrefix('1')}survivor transcript';
      _seedSurvivorTranscripts(
        id: id,
        survivorPath: survivor,
        text: speakerText,
      );
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => 'deleted_path_offline_text',
      );
      final asr = _HybridAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: RecordingSecretStore(initial: 'sk-test'),
        httpClient: http,
      )..setHealth(AsrServiceHealth.ready);
      addTearDown(asr.dispose);
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.loadAsrSettings();
      c.exportedPaths = <String>[survivor, deletedPath];
      c.localPathsByFileId[id] = survivor;
      await c.setAsrEnabled(true);
      expect(c.speakerAliasesByFileId[id], <String, String>{'1': 'Alice'});

      final outcome = await c.transcribeLocalExport(deletedPath);
      expect(outcome.status, LocalTranscriptionStatus.done);

      final result = await c.deleteLocalExports(<String>[deletedPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      // The deleted path's text is gone from the shared id slot; the speaker
      // names of the surviving recording stay with the id and its path.
      expect(c.transcriptsByFileId[id], isNull);
      expect(disk.byFileId[id], isNull);
      expect(c.transcriptsByPath[deletedPath], isNull);
      expect(c.speakerAliasesByFileId[id], <String, String>{'1': 'Alice'});
      expect(disk.aliasesByFileId[id], <String, String>{'1': 'Alice'});
      expect(c.speakerAliasesByPath[survivor], <String, String>{'1': 'Alice'});
      expect(disk.aliasesByPath[survivor], <String, String>{'1': 'Alice'});
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        'Alice${String.fromCharCode(0xFF1A)}survivor transcript',
      );
    },
  );

  test(
    'a speaker rename on the survivor path during a keep-id delete window is kept',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final survivor = p.join(_root.exportsDir.path, '$id.opus');
      final deletedPath = p.join(_root.exportsDir.path, '${id}_old.wav');
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      await File(survivor)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      await File(deletedPath).writeAsBytes(wavBytes, flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, survivor, 7);
      _recordWav(provenance, deletedPath, wavBytes.length, 3);
      final speakerText = '${_speakerPrefix('1')}survivor transcript';
      _seedSurvivorTranscripts(
        id: id,
        survivorPath: survivor,
        text: speakerText,
      );
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => 'deleted_path_offline_text',
      );
      final asr = _HybridAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: RecordingSecretStore(initial: 'sk-test'),
        httpClient: http,
      )..setHealth(AsrServiceHealth.ready);
      addTearDown(asr.dispose);
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.loadAsrSettings();
      c.exportedPaths = <String>[survivor, deletedPath];
      c.localPathsByFileId[id] = survivor;
      await c.setAsrEnabled(true);

      final outcome = await c.transcribeLocalExport(deletedPath);
      expect(outcome.status, LocalTranscriptionStatus.done);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != deletedPath) return;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      addTearDown(() {
        RecorderController.debugDeleteBeforeUnlinkGate = null;
        if (!release.isCompleted) release.complete();
      });

      final pending = c.deleteLocalExports(<String>[deletedPath]);
      await entered.future;
      await c.renameTranscriptSpeaker(survivor, '1', 'Bob');
      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      expect(c.transcriptsByFileId[id], isNull);
      expect(disk.byFileId[id], isNull);
      expect(c.transcriptsByPath[deletedPath], isNull);
      expect(c.transcriptsByPath[survivor], speakerText);
      expect(c.speakerAliasesByPath[survivor], <String, String>{'1': 'Bob'});
      expect(c.speakerAliasesByFileId[id], <String, String>{'1': 'Bob'});
      expect(disk.aliasesByPath[survivor], <String, String>{'1': 'Bob'});
      expect(disk.aliasesByFileId[id], <String, String>{'1': 'Bob'});
      expect(
        c.recordingView(RecordingReference(fileId: id)).text,
        'Bob${String.fromCharCode(0xFF1A)}survivor transcript',
      );
    },
  );
}

String _speakerPrefix(String id) =>
    '${String.fromCharCodes(const <int>[0x8BF4, 0x8BDD, 0x4EBA])} '
    '$id${String.fromCharCode(0xFF1A)}';

void _recordOpus(ExportProvenanceIndex index, String path, int identity) {
  final fp = LocalFileFingerprint.capture(path, expectedLength: 160)!;
  index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: 160,
    deviceId: _deviceId,
    bytes: 160,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

/// Seeds the pre-delete transcript store with a same-id survivor's id-keyed
/// and path-keyed text, segments, aliases and metadata.
void _seedSurvivorTranscripts({
  required int id,
  required String survivorPath,
  required String text,
}) {
  final meta = TranscriptMetadata(sourceLanguage: 'zh-CN', revision: 3);
  final translated = RecordingTranslation(
    text: 'survivor translation',
    sourceLanguage: 'zh-CN',
    targetLanguage: 'en-US',
    provider: SttProvider.apple,
    sourceRevision: 3,
  );
  final seg = TranscriptSegment(startMs: 0, endMs: 400, text: text);
  _root.transcriptsFile.parent.createSync(recursive: true);
  _root.transcriptsFile.writeAsStringSync(
    jsonEncode(
      TranscriptStore.encode(
        byPath: <String, String>{survivorPath: text},
        byFileId: <int, String>{id: text},
        aliasesByPath: <String, Map<String, String>>{
          survivorPath: <String, String>{'1': 'Alice'},
        },
        aliasesByFileId: <int, Map<String, String>>{
          id: <String, String>{'1': 'Alice'},
        },
        metadata: <String, TranscriptMetadata>{
          'file:$id': meta,
          'path:$survivorPath': meta,
        },
        translations: <String, RecordingTranslation>{
          'file:$id': translated,
          'path:$survivorPath': translated,
        },
        segmentsByPath: <String, List<TranscriptSegment>>{
          survivorPath: <TranscriptSegment>[seg],
        },
        segmentsByFileId: <int, List<TranscriptSegment>>{
          id: <TranscriptSegment>[seg],
        },
      ),
    ),
    flush: true,
  );
}

void _recordWav(
  ExportProvenanceIndex index,
  String path,
  int length,
  int identity,
) {
  final fp = LocalFileFingerprint.capture(path, expectedLength: length)!;
  index.recordVerified(
    path: path,
    role: ExportFileRole.wav,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: length,
    deviceId: _deviceId,
    bytes: length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}

class _HybridAsr extends AsrService {
  _HybridAsr({
    required Future<AsrSettings> Function() settingsLoader,
    required AsrSecretStore secretStore,
    required AsrHttpClient httpClient,
  }) : super.forTesting(
          settingsLoader: settingsLoader,
          secretStore: secretStore,
          httpClient: httpClient,
          pcmPort: 0,
          logSink: _discardLog,
        );

  static void _discardLog(String _) {}

  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  @override
  AsrSettings settings = _offlineSettings;

  @override
  Future<void> setEnabled(bool enabled) async {}

  void emit(AsrEvent event) => _events.add(event);

  void setHealth(AsrServiceHealth value) => _health.value = value;

  @override
  Stream<AsrEvent> get events => _events.stream;

  @override
  ValueListenable<AsrServiceHealth> get health => _health;

  @override
  Future<AsrAvailability> probe() async {
    if (_health.value == AsrServiceHealth.unknown) {
      _health.value = AsrServiceHealth.stopped;
    }
    return const AsrAvailability.ok();
  }

  @override
  void start() {}

  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 400)}) async {
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) {}
  @override
  void bindFile(int takeToken, int fileId) {}
  @override
  void stopTake(int takeToken) {}
  @override
  void pauseTake(int takeToken) {}
  @override
  void resumeTake(int takeToken) {}
}

RecorderController _newController({
  required _FakeBle ble,
  required TakeIdentityStore store,
  required AsrService asr,
  ExportProvenanceIndex? provenance,
}) {
  final fixedNow = DateTime.now();
  final c = RecorderController(
    loadPersistedState: true,
    ble: ble,
    wifi: _SilentWifi(),
    exportProvenance: provenance,
    clock: () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  addTearDown(c.dispose);
  c
    ..connected = true
    ..encryptReady = true
    ..bound = true
    ..phase = AppPhase.ready;
  return c;
}

Future<void> _awaitLoaded(RecorderController c) async {
  await c.transcriptsReady;
  await _until(() => c.settingsReady, reason: 'settings loaded');
  await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
  await Future<void>.delayed(Duration.zero);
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
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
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
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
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
