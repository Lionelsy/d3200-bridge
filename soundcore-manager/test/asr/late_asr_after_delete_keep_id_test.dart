// Same-id survivor transcript state under a late write for a deleted export.
//
// One numeric recording id can carry two local exports of different
// recordings (`<id>.opus` and `<id>_old.opus`). Deleting one of them must
// leave the surviving recording's id-keyed and path-keyed transcript state
// untouched even when a late live final or an offline transcription result of
// the deleted take arrives while the delete is in flight. All fixtures are
// synthetic temporary files; no device, socket or fixed port is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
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

const String _deviceId = 'DEV-ASR';
const int _survivorRevision = 3;
const String _survivorText = 'survivor id transcript';
const String _survivorAlias = 'survivor speaker';
const String _survivorSegment = 'survivor segment';
const String _survivorTranslation = 'survivor translation';
const String _deletedText = 'deleted take late text';
const String _offlineText = 'offline result text';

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
    _root = await installAppTestRoot('late_asr_keep_id_');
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
    await _drainTranscriptWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await _drainTranscriptWrites();
    _deleteIfExists(_root.exportsDir);
    _deleteIfExists(File(_root.transcriptsFile.path));
    _deleteIfExists(File('${_root.transcriptsFile.path}.tmp'));
    _deleteIfExists(_journalFile);
    _deleteIfExists(File('${_journalFile.path}.bak'));
    TranscriptStore.debugLoadGate = null;
    RecorderController.debugDeleteBeforeUnlinkGate = null;
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
  });

  tearDown(() async {
    TranscriptStore.debugLoadGate = null;
    RecorderController.debugDeleteBeforeUnlinkGate = null;
    _deleteIfExists(_root.exportsDir);
  });

  test(
    'keep-id survivor state is restored after a late final stored while the '
    'deleted export unlink is held',
    () async {
      final f = await _seedKeepId();
      final c = f.controller;
      await c.setAsrEnabled(true);
      _expectSeededSurvivorVisible(f);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != f.deletedPath) return;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };

      final pending = c.deleteLocalExports(<String>[f.deletedPath]);
      await entered.future;
      // The delete is held immediately before the selected path is unlinked,
      // after the top-of-call snapshot; the deleted take is attributed to the
      // deleted path only (its ledger row carries exactPath), never bound as
      // owner at snapshot time.
      f.asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: f.deletedToken,
          fileId: f.id,
          text: _deletedText,
        ),
      );
      await _until(
        () => c.transcriptsByFileId[f.id] == _deletedText,
        reason: 'the late final is stored while the unlink is held',
      );
      expect(c.asrFinalTokenFor(f.id), f.deletedToken);
      expect(c.asrOwnerTokenFor(f.id), f.deletedToken);
      expect(c.transcriptsByPath[f.deletedPath], _deletedText);

      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(f.deletedPath).existsSync(), isFalse);
      expect(File(f.survivorPath).existsSync(), isTrue);
      await _expectSurvivorIntact(
        c: c,
        id: f.id,
        deletedPath: f.deletedPath,
        survivorPath: f.survivorPath,
        survivorPathKeyed: false,
        forbiddenText: _deletedText,
      );
    },
  );

  test(
    'keep-id survivor state survives a late final stored right after the '
    'delete call starts',
    () async {
      final f = await _seedKeepId();
      final c = f.controller;
      await c.setAsrEnabled(true);
      _expectSeededSurvivorVisible(f);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != f.deletedPath) return;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };

      final pending = c.deleteLocalExports(<String>[f.deletedPath]);
      // Emitted right after the call: the top-of-call snapshot is already
      // taken, so the final lands in the pre-unlink window and is stored
      // before the delete's revoke pass runs.
      f.asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: f.deletedToken,
          fileId: f.id,
          text: _deletedText,
        ),
      );
      await _until(
        () =>
            entered.isCompleted && c.transcriptsByFileId[f.id] == _deletedText,
        reason: 'the late final lands after the snapshot while delete waits',
      );
      expect(c.asrFinalTokenFor(f.id), f.deletedToken);
      expect(c.transcriptsByPath[f.deletedPath], _deletedText);

      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(f.deletedPath).existsSync(), isFalse);
      await _expectSurvivorIntact(
        c: c,
        id: f.id,
        deletedPath: f.deletedPath,
        survivorPath: f.survivorPath,
        survivorPathKeyed: false,
        forbiddenText: _deletedText,
      );
    },
  );

  test(
    'keep-id delete keeps the survivor id state and drops the bound owner '
    'token when no final arrived',
    () async {
      final id = _newFileId();
      _writeTranscriptsJson(
        _survivorTranscriptJson(
          id: id,
          text: _survivorText,
          alias: _survivorAlias,
          segment: _survivorSegment,
          translation: _survivorTranslation,
        ),
      );
      final provenance = ExportProvenanceIndex(enabled: false);
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
        withDevice: true,
      );
      await _awaitLoaded(c);
      await c.setAsrEnabled(true);

      // Real App take: the bind/live edge claims the take token as the file's
      // owner and the journal records the exact path; no final ever arrives.
      final deletedToken = await _beginAppTake(
        c,
        ble,
        fileId: id,
        sequences: [0, 1],
      );
      final opusPath = await _exportPath(c, id);
      await _stopFlow(c, ble);
      await _until(
        () => !c.recordingView(RecordingReference(fileId: id)).audioLocked,
        reason: 'the finished take no longer locks its local copy',
      );
      expect(provenance.recordFor(opusPath)?.identity, greaterThan(0));
      expect(store.identityForFile(id)?.token, deletedToken);
      expect(store.identityForFile(id)?.exactPath, opusPath);
      expect(c.asrOwnerTokenFor(id), deletedToken);
      expect(c.asrFinalTokenFor(id), isNull);
      expect(c.transcriptsByFileId[id], _survivorText);

      // Created after the take ended: a fresh live open quarantines (and
      // retires the id-keyed state of) any same-id sibling that existed then.
      final survivorPath = await _writeExport(
        id,
        suffix: '_old.opus',
        fill: 0x22,
      );

      final result = await c.deleteLocalExports(<String>[opusPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(opusPath).existsSync(), isFalse);
      expect(File(survivorPath).existsSync(), isTrue);
      expect(c.asrOwnerTokenFor(id), isNull);
      expect(c.asrOwnerTokenFor(id), isNot(deletedToken));
      await _expectSurvivorIntact(
        c: c,
        id: id,
        deletedPath: opusPath,
        survivorPath: survivorPath,
        survivorPathKeyed: false,
        forbiddenText: _deletedText,
      );
    },
  );

  test(
    'keep-id delete of the non-preferred legacy path keeps the preferred '
    'survivor path and id state',
    () async {
      final f = await _seedKeepId(
        swapDeletedToOld: true,
        survivorPathKeyed: true,
      );
      final c = f.controller;
      await c.setAsrEnabled(true);
      expect(f.deletedPath, endsWith('_old.opus'));
      expect(c.localPathsByFileId[f.id], f.survivorPath);
      _expectSeededSurvivorVisible(f);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != f.deletedPath) return;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };

      final pending = c.deleteLocalExports(<String>[f.deletedPath]);
      await entered.future;
      // The late final resolves its write path through localPathsByFileId and
      // lands on the preferred survivor path, not on the deleted path.
      f.asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: f.deletedToken,
          fileId: f.id,
          text: _deletedText,
        ),
      );
      await _until(
        () =>
            c.transcriptsByPath[f.survivorPath] == _deletedText &&
            c.transcriptsByFileId[f.id] == _deletedText,
        reason: 'the late final resolved its write path to the survivor path',
      );
      expect(c.asrFinalTokenFor(f.id), f.deletedToken);

      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(f.deletedPath).existsSync(), isFalse);
      expect(File(f.survivorPath).existsSync(), isTrue);
      await _expectSurvivorIntact(
        c: c,
        id: f.id,
        deletedPath: f.deletedPath,
        survivorPath: f.survivorPath,
        survivorPathKeyed: true,
        forbiddenText: _deletedText,
      );
    },
  );

  test(
    'keep-id speaker rename works on the survivor path and is refused for the '
    'deleted path',
    () async {
      final speakerText = '${_speakerPrefix('1')}survivor speaker line';
      final f = await _seedKeepId(
        survivorText: speakerText,
        survivorAlias: 'Old Name',
      );
      final c = f.controller;

      final result = await c.deleteLocalExports(<String>[f.deletedPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(c.transcriptsByFileId[f.id], speakerText);
      expect(c.transcriptSegmentsByFileId[f.id], hasLength(1));
      expect(c.speakerAliasesByFileId[f.id], <String, String>{'1': 'Old Name'});
      expect(c.asrFinalTokenFor(f.id), isNull);
      expect(c.asrOwnerTokenFor(f.id), isNull);
      expect(c.localPathsByFileId[f.id], f.survivorPath);
      expect(c.transcriptsByPath.containsKey(f.deletedPath), isFalse);
      expect(
        c.recordingView(RecordingReference(fileId: f.id)).text,
        contains('Old Name'),
      );

      await c.renameTranscriptSpeaker(f.survivorPath, '1', 'Survivor Name');
      expect(c.speakerAliasesByPath[f.survivorPath], <String, String>{
        '1': 'Survivor Name',
      });
      expect(c.speakerAliasesByFileId[f.id], <String, String>{
        '1': 'Survivor Name',
      });
      expect(c.transcriptForPath(f.survivorPath), contains('Survivor Name'));

      final aliasesByPathBefore = _copyAliases(c.speakerAliasesByPath);
      final aliasesByFileIdBefore = _copyAliases(c.speakerAliasesByFileId);
      await expectLater(
        c.renameTranscriptSpeaker(f.deletedPath, '1', 'Other Name'),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message,
            'message',
            AppL10n.current.errorSpeakerNotFound,
          ),
        ),
      );
      expect(c.speakerAliasesByPath, aliasesByPathBefore);
      expect(c.speakerAliasesByFileId, aliasesByFileIdBefore);
      expect(c.speakerAliasesByPath.containsKey(f.deletedPath), isFalse);
      expect(c.transcriptForPath(f.survivorPath), contains('Survivor Name'));
      await _drainTranscriptWrites();
      final stored = await TranscriptStore.load();
      expect(stored.aliasesByFileId[f.id], <String, String>{
        '1': 'Survivor Name',
      });
      expect(stored.aliasesByPath.containsKey(f.deletedPath), isFalse);
      expect(stored.aliasesByPath[f.survivorPath], <String, String>{
        '1': 'Survivor Name',
      });
    },
  );

  test(
    'keep-id offline transcription commit after its recording was deleted is '
    'refused',
    () async {
      final id = _newFileId();
      final opusPath = await _writeExport(id, suffix: '.opus', fill: 0x11);
      final wavBytes = wavForOpus(opusFrameBytes * 2);
      final wavPath = p.join(_root.exportsDir.path, '$id.wav');
      await File(wavPath).writeAsBytes(wavBytes, flush: true);
      final wavModified = (await File(wavPath).stat()).modified;
      final survivorPath = await _writeExport(
        id,
        suffix: '_old.opus',
        fill: 0x22,
      );
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, opusPath, 7);
      _writeTranscriptsJson(
        _survivorTranscriptJson(
          id: id,
          text: _survivorText,
          alias: _survivorAlias,
          segment: _survivorSegment,
          translation: _survivorTranslation,
        ),
      );
      final store = _newStore();
      await store.load();
      final uploadStarted = Completer<void>();
      final uploadRelease = Completer<void>();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          if (!uploadStarted.isCompleted) uploadStarted.complete();
          await uploadRelease.future;
          return _offlineText;
        },
      );
      final secret = RecordingSecretStore(initial: 'sk-test');
      final asr = _LocalAsr(
        settingsLoader: () async => _offlineSettings,
        secretStore: secret,
        httpClient: http,
      );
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
      expect(c.localPathsByFileId[id], opusPath);

      final release = Completer<void>();
      final entered = Completer<void>();
      RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
        if (candidate != opusPath && candidate != wavPath) return;
        if (entered.isCompleted) return;
        entered.complete();
        await release.future;
      };

      // The synchronous pre-check passes before the job claims; the delete is
      // then held at the unlink while the offline job captures the delete
      // sequence at claim and starts its upload.
      final pending = c.deleteLocalExports(<String>[opusPath]);
      await entered.future;
      final outcomeFuture = c.transcribeLocalExport(wavPath);
      await uploadStarted.future;
      release.complete();
      final result = await pending;
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(opusPath).existsSync(), isFalse);
      expect(File(wavPath).existsSync(), isFalse);

      // Restore the source with identical bytes and modification time so the
      // reader's own post-upload change check passes and the transcript commit
      // path is reached; the delete-sequence guard must refuse that commit.
      await File(wavPath).writeAsBytes(wavBytes, flush: true);
      await File(wavPath).setLastModified(wavModified);
      uploadRelease.complete();

      final outcome = await outcomeFuture;
      expect(outcome.status, LocalTranscriptionStatus.failed);
      expect(outcome.message, AppL10n.current.errorRecordingNotFoundRefresh);
      expect(outcome.text, isEmpty);
      await _expectSurvivorIntact(
        c: c,
        id: id,
        deletedPath: opusPath,
        survivorPath: survivorPath,
        survivorPathKeyed: false,
        forbiddenText: _offlineText,
        extraDeletedPaths: <String>[wavPath],
      );
    },
  );
}

// ---------------------------------------------------------------------------
// Fixtures and helpers

/// The diarization prefix grammar in `transcript_text.dart` is localized to
/// U+8BF4 U+8BDD U+4EBA followed by an id and U+FF1A. The code points are
/// spelled explicitly so this test source stays ASCII.
String _speakerPrefix(String id) =>
    '${String.fromCharCodes(const <int>[0x8BF4, 0x8BDD, 0x4EBA])} '
    '$id${String.fromCharCode(0xFF1A)}';

class _KeepFixture {
  _KeepFixture({
    required this.id,
    required this.deletedPath,
    required this.survivorPath,
    required this.preferredPath,
    required this.deletedToken,
    required this.survivorText,
    required this.survivorAlias,
    required this.ble,
    required this.asr,
    required this.store,
    required this.provenance,
    required this.controller,
  });

  final int id;
  final String deletedPath;
  final String survivorPath;

  /// The id's preferred path before the delete (the canonical `.opus`, which
  /// carries the recorded identity 7 in both layouts).
  final String preferredPath;
  final int deletedToken;
  final String survivorText;
  final String survivorAlias;
  final _FakeBle ble;
  final _FakeAsr asr;
  final TakeIdentityStore store;
  final ExportProvenanceIndex provenance;
  final RecorderController controller;
}

Future<_KeepFixture> _seedKeepId({
  String survivorText = _survivorText,
  String survivorAlias = _survivorAlias,
  bool survivorPathKeyed = false,
  bool swapDeletedToOld = false,
}) async {
  final id = _newFileId();
  final opusPath = await _writeExport(id, suffix: '.opus', fill: 0x11);
  final oldPath = await _writeExport(id, suffix: '_old.opus', fill: 0x22);
  // Default: the canonical `.opus` is the recorded recording (identity 7) and
  // is selected for deletion; the legacy `_old.opus` (unrecorded, identity 0)
  // survives. With swapDeletedToOld the canonical `.opus` (identity 7) is the
  // preferred survivor and the selected `_old.opus` carries identity 3, so the
  // two recordings still differ and keepId applies.
  final survivorPath = swapDeletedToOld ? opusPath : oldPath;
  final deletedPath = swapDeletedToOld ? oldPath : opusPath;
  final provenance = ExportProvenanceIndex(enabled: false);
  _recordOpus(provenance, opusPath, 7);
  if (swapDeletedToOld) {
    _recordOpus(provenance, oldPath, 3);
  }
  _writeTranscriptsJson(
    _survivorTranscriptJson(
      id: id,
      text: survivorText,
      alias: survivorAlias,
      segment: _survivorSegment,
      translation: _survivorTranslation,
      survivorPathKeyed: survivorPathKeyed,
      survivorPath: survivorPath,
    ),
  );
  final store = _newStore();
  await store.load();
  final token = _nextDeletedToken();
  _seedFinalizedTake(
    store,
    token: token,
    fileId: id,
    exactPath: deletedPath,
  );
  final ble = _FakeBle();
  addTearDown(ble.dispose);
  final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
  final c = _newController(
    ble: ble,
    store: store,
    asr: asr,
    provenance: provenance,
  );
  await _awaitLoaded(c);
  return _KeepFixture(
    id: id,
    deletedPath: deletedPath,
    survivorPath: survivorPath,
    preferredPath: opusPath,
    deletedToken: token,
    survivorText: survivorText,
    survivorAlias: survivorAlias,
    ble: ble,
    asr: asr,
    store: store,
    provenance: provenance,
    controller: c,
  );
}

void _expectSeededSurvivorVisible(_KeepFixture f) {
  final c = f.controller;
  final id = f.id;
  expect(c.transcriptsByFileId[id], f.survivorText);
  expect(c.speakerAliasesByFileId[id], <String, String>{'1': f.survivorAlias});
  expect(c.asrFinalTokenFor(id), isNull);
  expect(c.asrOwnerTokenFor(id), isNull);
  expect(c.localPathsByFileId[id], f.preferredPath);
  final view = c.recordingView(RecordingReference(fileId: id));
  expect(view.path, f.preferredPath);
  expect(view.text, f.survivorText);
  expect(view.translation?.text, _survivorTranslation);
  expect(view.sourceLanguage, 'zh-CN');
}

Future<void> _expectSurvivorIntact({
  required RecorderController c,
  required int id,
  required String deletedPath,
  required String survivorPath,
  required bool survivorPathKeyed,
  required String forbiddenText,
  List<String> extraDeletedPaths = const <String>[],
}) async {
  await _drainTranscriptWrites();
  final deletedPaths = <String>[deletedPath, ...extraDeletedPaths];
  final expectedSegment = TranscriptSegment(
    startMs: 0,
    endMs: 400,
    text: _survivorSegment,
  );

  // In-memory id-keyed state and tokens.
  expect(c.transcriptsByFileId[id], _survivorText);
  expect(c.transcriptSegmentsByFileId[id], <TranscriptSegment>[
    expectedSegment,
  ]);
  expect(c.speakerAliasesByFileId[id], <String, String>{'1': _survivorAlias});
  expect(c.asrFinalTokenFor(id), isNull);
  expect(c.asrOwnerTokenFor(id), isNull);
  expect(c.localPathsByFileId[id], survivorPath);
  final view = c.recordingView(RecordingReference(fileId: id));
  expect(view.path, survivorPath);
  expect(view.text, _survivorText);
  expect(view.segments, <TranscriptSegment>[expectedSegment]);
  expect(view.translation?.text, _survivorTranslation);
  expect(view.sourceLanguage, 'zh-CN');
  expect(view.live, isFalse);

  // Deleted paths carry no path-keyed state; no late text is visible anywhere.
  for (final path in deletedPaths) {
    expect(c.transcriptsByPath.containsKey(path), isFalse);
    expect(c.transcriptSegmentsByPath.containsKey(path), isFalse);
    expect(c.speakerAliasesByPath.containsKey(path), isFalse);
  }
  if (survivorPathKeyed) {
    expect(c.transcriptsByPath[survivorPath], _survivorText);
    expect(c.transcriptSegmentsByPath[survivorPath], <TranscriptSegment>[
      expectedSegment,
    ]);
    expect(c.speakerAliasesByPath[survivorPath], <String, String>{
      '1': _survivorAlias,
    });
  } else {
    expect(c.transcriptsByPath.containsKey(survivorPath), isFalse);
  }
  expect(
    c.transcriptsByFileId.values.any((t) => t.contains(forbiddenText)),
    isFalse,
  );
  expect(
    c.transcriptsByPath.values.any((t) => t.contains(forbiddenText)),
    isFalse,
  );

  // The persisted store holds exactly the survivor state.
  final stored = await TranscriptStore.load();
  expect(stored.byFileId[id], _survivorText);
  expect(stored.segmentsByFileId[id], <TranscriptSegment>[expectedSegment]);
  expect(stored.aliasesByFileId[id], <String, String>{'1': _survivorAlias});
  expect(stored.metadata['file:$id']?.providerId, SttProvider.apple.name);
  expect(stored.metadata['file:$id']?.sourceLanguage, 'zh-CN');
  expect(stored.metadata['file:$id']?.revision, _survivorRevision);
  expect(stored.translations['file:$id']?.text, _survivorTranslation);
  for (final path in deletedPaths) {
    expect(stored.byPath.containsKey(path), isFalse);
    expect(stored.segmentsByPath.containsKey(path), isFalse);
    expect(stored.aliasesByPath.containsKey(path), isFalse);
    expect(stored.metadata.containsKey('path:$path'), isFalse);
    expect(stored.translations.containsKey('path:$path'), isFalse);
  }
  if (survivorPathKeyed) {
    expect(stored.byPath[survivorPath], _survivorText);
    expect(stored.segmentsByPath[survivorPath], <TranscriptSegment>[
      expectedSegment,
    ]);
    expect(stored.aliasesByPath[survivorPath], <String, String>{
      '1': _survivorAlias,
    });
    expect(
      stored.metadata['path:$survivorPath']?.revision,
      _survivorRevision,
    );
    expect(
      stored.translations['path:$survivorPath']?.text,
      _survivorTranslation,
    );
  } else {
    expect(stored.byPath.containsKey(survivorPath), isFalse);
  }
  expect(
    stored.byFileId.values.any((t) => t.contains(forbiddenText)),
    isFalse,
  );
  expect(stored.byPath.values.any((t) => t.contains(forbiddenText)), isFalse);
  expect(
    stored.segmentsByFileId.values
        .expand((segments) => segments)
        .any((segment) => segment.text.contains(forbiddenText)),
    isFalse,
  );
  expect(
    stored.segmentsByPath.values
        .expand((segments) => segments)
        .any((segment) => segment.text.contains(forbiddenText)),
    isFalse,
  );
}

int _deletedTokenSeq = 910000000;
int _nextDeletedToken() => ++_deletedTokenSeq;

Future<String> _writeExport(
  int id, {
  String suffix = '.opus',
  required int fill,
}) async {
  await _root.exportsDir.create(recursive: true);
  final path = p.join(_root.exportsDir.path, '$id$suffix');
  await File(path).writeAsBytes(List<int>.filled(160, fill), flush: true);
  return path;
}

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

Map<String, dynamic> _survivorTranscriptJson({
  required int id,
  required String text,
  required String alias,
  required String segment,
  required String translation,
  bool survivorPathKeyed = false,
  String? survivorPath,
}) {
  final meta = TranscriptMetadata(
    provider: SttProvider.apple,
    sourceLanguage: 'zh-CN',
    revision: _survivorRevision,
  );
  final translated = RecordingTranslation(
    text: translation,
    sourceLanguage: 'zh-CN',
    targetLanguage: 'en-US',
    provider: SttProvider.apple,
    sourceRevision: _survivorRevision,
  );
  final seg = TranscriptSegment(startMs: 0, endMs: 400, text: segment);
  return TranscriptStore.encode(
    byPath: survivorPathKeyed
        ? <String, String>{survivorPath!: text}
        : <String, String>{},
    byFileId: <int, String>{id: text},
    aliasesByPath: survivorPathKeyed
        ? <String, Map<String, String>>{
            survivorPath!: <String, String>{'1': alias},
          }
        : <String, Map<String, String>>{},
    aliasesByFileId: <int, Map<String, String>>{
      id: <String, String>{'1': alias},
    },
    metadata: <String, TranscriptMetadata>{
      'file:$id': meta,
      if (survivorPathKeyed) 'path:$survivorPath': meta,
    },
    translations: <String, RecordingTranslation>{
      'file:$id': translated,
      if (survivorPathKeyed) 'path:$survivorPath': translated,
    },
    segmentsByPath: survivorPathKeyed
        ? <String, List<TranscriptSegment>>{
            survivorPath!: <TranscriptSegment>[seg],
          }
        : <String, List<TranscriptSegment>>{},
    segmentsByFileId: <int, List<TranscriptSegment>>{
      id: <TranscriptSegment>[seg],
    },
  );
}

void _writeTranscriptsJson(Map<String, dynamic> data) {
  final file = _root.transcriptsFile;
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data), flush: true);
}

void _seedFinalizedTake(
  TakeIdentityStore store, {
  required int token,
  required int fileId,
  required String exactPath,
}) {
  final started = DateTime(2026, 1, 1, 12);
  store.record(
    TakeIdentity(
      token: token,
      fileId: fileId,
      owner: TakeOwner.app,
      phase: TakePhase.finalized,
      startedAt: started,
      updatedAt: started.add(const Duration(seconds: 5)),
      exactPath: exactPath,
    ),
  );
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _newController({
  required _FakeBle ble,
  required TakeIdentityStore store,
  required AsrService asr,
  ExportProvenanceIndex? provenance,
  bool withDevice = false,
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
  if (withDevice) {
    c.activeDevice = ScannedDevice(
      id: _deviceId,
      name: 'Recorder $_deviceId',
      rssi: -50,
    );
  }
  return c;
}

Future<void> _awaitLoaded(RecorderController c) async {
  await c.transcriptsReady;
  await _until(() => c.settingsReady, reason: 'settings loaded');
  await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
  await Future<void>.delayed(Duration.zero);
}

Map<K, Map<String, String>> _copyAliases<K>(
  Map<K, Map<String, String>> source,
) => <K, Map<String, String>>{
  for (final entry in source.entries)
    entry.key: Map<String, String>.from(entry.value),
};

void _deleteIfExists(FileSystemEntity entity) {
  try {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    entity.deleteSync(recursive: true);
  } catch (_) {}
}

Future<void> _drainTranscriptWrites() async {
  for (var i = 0; i < 6; i++) {
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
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

// ---------------------------------------------------------------------------
// App-take flow helpers

Future<int> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0],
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
  expect(token, isNotNull);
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

Future<String> _exportPath(RecorderController c, int fileId) async {
  await _until(() => c.localPathsByFileId[fileId] != null);
  return c.localPathsByFileId[fileId]!;
}

int _fileIdCounter = 0;
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
}

// ---------------------------------------------------------------------------
// Test doubles

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}

class _LocalAsr extends AsrService {
  _LocalAsr({
    super.settingsLoader,
    super.secretStore,
    super.httpClient,
  }) : super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}

  final List<int> startTakeTokens = <int>[];

  @override
  void startTake(int takeToken, {int? fileId}) {
    startTakeTokens.add(takeToken);
  }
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

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));
}

class _FakeAsr extends AsrService {
  _FakeAsr() : super.forTesting();
  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);
  int startCalls = 0;
  int stopCalls = 0;
  int probeCalls = 0;
  final List<int> startTakeTokens = <int>[];
  final List<({int token, int fileId})> bindFileCalls = [];
  final List<int> stopTakeTokens = <int>[];
  final List<int> pauseTakeTokens = <int>[];
  final List<int> resumeTakeTokens = <int>[];
  final List<bool> setEnabledCalls = <bool>[];

  @override
  AsrSettings settings = const AsrSettings();
  AsrAvailability probeResult = const AsrAvailability.ok();

  @override
  Future<AsrSettings> loadSettings() async => settings;
  @override
  Future<void> setEnabled(bool enabled) async => setEnabledCalls.add(enabled);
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
  Future<void> stop({Duration grace = const Duration(milliseconds: 400)}) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) =>
      startTakeTokens.add(takeToken);
  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));
  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);
  @override
  void pauseTake(int takeToken) => pauseTakeTokens.add(takeToken);
  @override
  void resumeTake(int takeToken) => resumeTakeTokens.add(takeToken);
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
