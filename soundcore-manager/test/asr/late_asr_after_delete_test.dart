// Late ASR writes after a local recording was deleted.
//
// A successful `deleteLocalExports` must revoke every ASR-authored write
// right of that recording: late finals, late partials, in-flight commits,
// preserved drafts, offline transcription commits and speaker alias renames.
// A failed delete revokes nothing, and a new take on a reused file id must
// keep landing. Host tests use a scripted BLE wire, an isolated temporary
// app root and in-memory ASR fakes; no device, socket or real `17890` server
// is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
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
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late File _journalFile;

const String _deviceId = 'DEV-ASR';

/// Diarized speaker line written in ASCII source form: the default Chinese
/// speaker prefix (`speaker 1:`), matching the app's transcript format.
const String _speakerText = '\u8bf4\u8bdd\u4eba 1\uff1alate text';

const AsrSettings _legacyAsrSettings = AsrSettings(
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
    _root = await installAppTestRoot('late_asr_delete_');
    _journalFile = File(
      p.join(_root.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    _forceUnlockRoot();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    _deleteIfExists(_journalFile);
    _deleteIfExists(File('${_journalFile.path}.bak'));
    if (_root.exportsDir.existsSync()) {
      for (final entity in _root.exportsDir.listSync(recursive: true)) {
        if (entity is Directory) continue;
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
    _deleteIfExists(_root.transcriptsFile);
    _deleteIfExists(File('${_root.transcriptsFile.path}.tmp'));
    TranscriptStore.debugLoadGate = null;
    WavCleanupMarkerStore.debugRemoveGate = null;
  });

  tearDown(() async {
    TranscriptStore.debugLoadGate = null;
    WavCleanupMarkerStore.debugRemoveGate = null;
    _forceUnlockRoot();
    await TranscriptStore.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('1. late final after delete is dropped from memory and disk', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(path).existsSync(), isFalse);

    asr.emit(
      AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: 'late_text'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.transcriptForPath(path), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    expect(c.transcriptSegmentsByFileId.containsKey(fileId), isFalse);
    expect(c.transcriptSegmentsByPath.containsKey(path), isFalse);
    expect(c.asrFinalTokenFor(fileId), isNull);
    expect(c.isTranscribingReference(ref), isFalse);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
    expect(disk.metadata.containsKey('path:$path'), isFalse);
    expect(disk.segmentsByFileId.containsKey(fileId), isFalse);
    expect(disk.segmentsByPath.containsKey(path), isFalse);
  });

  test('2. late partial during delete is not shown in the recording view', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: 'draft_text',
      ),
    );
    await _until(() => c.recordingView(ref).text == 'draft_text');
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        path: path,
        bytesReceived: 320,
        finalizeReason: 'recording_paused',
        takeToken: token,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recordingView(ref).text, 'draft_text');

    final entered = Completer<void>();
    final release = Completer<void>();
    WavCleanupMarkerStore.debugRemoveGate = () {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    };
    addTearDown(() {
      WavCleanupMarkerStore.debugRemoveGate = null;
      if (!release.isCompleted) release.complete();
    });

    final deleteFuture = c.deleteLocalExports([path]);
    await entered.future.timeout(const Duration(seconds: 5));
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: 'late_partial',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final viewAtGate = c.recordingView(ref).text;
    release.complete();
    final result = await deleteFuture;
    expect(result.deleted, 1);
    WavCleanupMarkerStore.debugRemoveGate = null;

    expect(viewAtGate, isEmpty);
    expect(c.recordingView(ref).text, isEmpty);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
  });

  test('3. final arriving inside the delete in-flight window is dropped', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: 'draft_text',
      ),
    );
    await _until(() => c.recordingView(ref).text == 'draft_text');
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    final entered = Completer<void>();
    final release = Completer<void>();
    WavCleanupMarkerStore.debugRemoveGate = () {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    };
    addTearDown(() {
      WavCleanupMarkerStore.debugRemoveGate = null;
      if (!release.isCompleted) release.complete();
    });

    final deleteFuture = c.deleteLocalExports([path]);
    await entered.future.timeout(const Duration(seconds: 5));
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: 'late_during_gate',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final midMem = c.transcriptsByFileId[fileId];
    release.complete();
    final result = await deleteFuture;
    expect(result.deleted, 1);
    WavCleanupMarkerStore.debugRemoveGate = null;
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(midMem, isNull);
    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.asrFinalTokenFor(fileId), isNull);
    expect(c.isTranscribingReference(ref), isFalse);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
  });

  test('4. turning ASR off after delete commits no preserved draft', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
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
        text: 'draft_text',
      ),
    );
    await _until(() => c.recordingView(ref).text == 'draft_text');
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);
    expect(File(path).existsSync(), isFalse);

    await c.setAsrEnabled(false);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.isTranscribingReference(ref), isFalse);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
    expect(disk.metadata.containsKey('path:$path'), isFalse);
  });

  test('5. stale speaker rename after delete throws and writes no alias', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: _speakerText,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));

    Object? caught;
    try {
      await c.renameTranscriptSpeaker(path, '1', 'Alice');
    } catch (error) {
      caught = error;
    }
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(caught, isA<ArgumentError>());
    expect(
      (caught as ArgumentError).message,
      AppL10n.current.errorSpeakerNotFound,
    );
    expect(c.transcriptsByPath[path], isNull);
    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.speakerAliasesByPath.containsKey(path), isFalse);
    expect(c.speakerAliasesByFileId.containsKey(fileId), isFalse);
    expect(disk.byPath[path], isNull);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.aliasesByPath.containsKey(path), isFalse);
    expect(disk.aliasesByFileId.containsKey(fileId), isFalse);
  });

  test('6. failed delete does not revoke a later final', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    Process.runSync('chflags', <String>['uchg', path]);
    addTearDown(() {
      if (File(path).existsSync()) {
        Process.runSync('chflags', <String>['nouchg', path]);
      }
    });
    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 0);
    expect(result.failed, hasLength(1));
    expect(File(path).existsSync(), isTrue);
    Process.runSync('chflags', <String>['nouchg', path]);

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: 'text_after_failed_delete',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == 'text_after_failed_delete',
      reason: 'final lands after failed delete',
    );
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByPath[path], 'text_after_failed_delete');
    expect(c.transcriptForPath(path), 'text_after_failed_delete');
    expect(c.asrFinalTokenFor(fileId), token);
    expect(disk.byFileId[fileId], 'text_after_failed_delete');
    expect(disk.byPath[path], 'text_after_failed_delete');
    expect(disk.metadata.containsKey('file:$fileId'), isTrue);
  });

  test('7. new take on the same file id lands while the old token stays dropped', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final tokenA = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final path = await _exportPath(c, fileId);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(RecordingReference(fileId: fileId)) ||
          !c.recording,
    );

    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);
    expect(File(path).existsSync(), isFalse);

    await _until(() => c.canStartRecording, reason: 'ready for a new take');
    final tokenB = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(tokenB, isNot(tokenA));
    final refB = await _currentRef(c, fileId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final newPath = c.localPathsByFileId[fileId]!;

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenB,
        fileId: fileId,
        text: 'take_b_text',
      ),
    );
    await _until(() => c.transcriptsByFileId[fileId] == 'take_b_text');
    await _stopFlow(c, ble);

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenA,
        fileId: fileId,
        text: 'late_take_a_text',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], 'take_b_text');
    expect(c.transcriptsByPath[newPath], 'take_b_text');
    expect(disk.byFileId[fileId], 'take_b_text');
    expect(disk.byPath[newPath], 'take_b_text');
    expect(c.recordingView(refB).text, 'take_b_text');
    expect(c.asrFinalTokenFor(fileId), tokenB);
  });

  test('7b. reuse floor on the file id does not block offline transcription', () async {
    final fileId = _newFileId();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => 'offline_floor_text',
    );
    final asr = _offlineAsr(
      secret: RecordingSecretStore(initial: 'sk-test'),
      http: http,
    );
    addTearDown(asr.dispose);
    final store = _newStore();
    final ble = _FakeBle();
    final c = _controller(ble, store, asr);
    addTearDown(c.dispose);
    await c.loadAsrSettings();

    // Establish a reuse floor for this file id through a device take that is
    // superseded for the same id.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'device take live for floor',
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));
    ble.emitStatus(0, durationSec: 1);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        path: _root.exportPath(fileId),
        bytesReceived: 0,
        finalizeReason: RealtimeStreamState.takeSupersededFinalizeReason,
        takeToken: deviceToken,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Write the offline export only after the device-take reuse boundary, so
    // the stream fresh open cannot quarantine it as an old sidecar.
    await _root.exportsDir.create(recursive: true);
    final wavPath = p.join(_root.exportsDir.path, '$fileId.wav');
    File(wavPath).writeAsBytesSync(
      wavForOpus(2 * opusFrameBytes),
      flush: true,
    );
    c.exportedPaths = <String>[wavPath];
    c.localPathsByFileId[fileId] = wavPath;
    final outcome = await c.transcribeLocalExport(wavPath);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'offline_floor_text');
    expect(c.transcriptsByPath[wavPath], 'offline_floor_text');
    expect(c.transcriptsByFileId[fileId], 'offline_floor_text');
    expect(disk.byPath[wavPath], 'offline_floor_text');
    expect(disk.byFileId[fileId], 'offline_floor_text');
  });

  test('7c. delete then offline re-transcription at the same path allows rename', () async {
    // Non-keepId deletion of the canonical export.
    final fileId = _newFileId();
    await _root.exportsDir.create(recursive: true);
    final wavPath = p.join(_root.exportsDir.path, '$fileId.wav');
    final wavBytes = wavForOpus(2 * opusFrameBytes);
    File(wavPath).writeAsBytesSync(wavBytes, flush: true);
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => _speakerText,
    );
    final asr = _offlineAsr(
      secret: RecordingSecretStore(initial: 'sk-test'),
      http: http,
    );
    addTearDown(asr.dispose);
    final store = _newStore();
    final ble = _FakeBle();
    final c = _controller(ble, store, asr);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    c.exportedPaths = <String>[wavPath];
    c.localPathsByFileId[fileId] = wavPath;

    final result = await c.deleteLocalExports([wavPath]);
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(wavPath).existsSync(), isFalse);

    File(wavPath).writeAsBytesSync(wavBytes, flush: true);
    final outcome = await c.transcribeLocalExport(wavPath);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, _speakerText);
    expect(c.transcriptsByPath[wavPath], _speakerText);
    expect(c.transcriptsByFileId[fileId], _speakerText);

    await c.renameTranscriptSpeaker(wavPath, '1', 'Alice');
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();
    expect(c.speakerAliasesByPath[wavPath], <String, String>{'1': 'Alice'});
    expect(c.speakerAliasesByFileId[fileId], <String, String>{'1': 'Alice'});
    expect(disk.byPath[wavPath], _speakerText);
    expect(disk.byFileId[fileId], _speakerText);
    expect(disk.aliasesByPath[wavPath], <String, String>{'1': 'Alice'});
    expect(disk.aliasesByFileId[fileId], <String, String>{'1': 'Alice'});
    c.dispose();

    // KeepId analog: deleting a recorded export leaves an unrecorded same-id
    // survivor; the deleted path can still be transcribed and renamed.
    final idKeep = _newFileId();
    final keepWav = p.join(_root.exportsDir.path, '$idKeep.wav');
    final survivor = p.join(_root.exportsDir.path, '${idKeep}_old.opus');
    File(keepWav).writeAsBytesSync(wavBytes, flush: true);
    File(survivor).writeAsBytesSync(List<int>.filled(160, 0x22), flush: true);
    final index = ExportProvenanceIndex(enabled: false);
    final fp = LocalFileFingerprint.capture(
      keepWav,
      expectedLength: wavBytes.length,
    )!;
    index.recordVerified(
      path: keepWav,
      role: ExportFileRole.wav,
      origin: ExportOrigin.ble,
      identity: 7,
      sourceVersion: 1,
      sourceBytes: wavBytes.length,
      deviceId: 'recorder-A',
      bytes: wavBytes.length,
      modifiedUs: fp.modifiedUs,
      changedUs: fp.changedUs,
      sampleDigest: fp.sampleDigest,
    );
    final http2 = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => _speakerText,
    );
    final asr2 = _offlineAsr(
      secret: RecordingSecretStore(initial: 'sk-test'),
      http: http2,
    );
    addTearDown(asr2.dispose);
    final store2 = _newStore();
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2, asr2, exportProvenance: index);
    addTearDown(c2.dispose);
    await c2.loadAsrSettings();
    c2.exportedPaths = <String>[keepWav, survivor];
    c2.localPathsByFileId[idKeep] = keepWav;

    final keepResult = await c2.deleteLocalExports([keepWav]);
    expect(keepResult.deleted, 1);
    expect(keepResult.failed, isEmpty);
    expect(File(keepWav).existsSync(), isFalse);
    expect(File(survivor).existsSync(), isTrue);

    File(keepWav).writeAsBytesSync(wavBytes, flush: true);
    final keepOutcome = await c2.transcribeLocalExport(keepWav);
    expect(keepOutcome.status, LocalTranscriptionStatus.done);
    expect(keepOutcome.text, _speakerText);
    expect(c2.transcriptsByPath[keepWav], _speakerText);
    expect(c2.transcriptsByFileId[idKeep], _speakerText);

    await c2.renameTranscriptSpeaker(keepWav, '1', 'Alice');
    await TranscriptStore.debugDrainPendingWrites();
    final disk2 = await TranscriptStore.load();
    expect(c2.speakerAliasesByPath[keepWav], <String, String>{'1': 'Alice'});
    expect(c2.speakerAliasesByFileId[idKeep], <String, String>{'1': 'Alice'});
    expect(disk2.byPath[keepWav], _speakerText);
    expect(disk2.byFileId[idKeep], _speakerText);
    expect(disk2.aliasesByPath[keepWav], <String, String>{'1': 'Alice'});
    expect(disk2.aliasesByFileId[idKeep], <String, String>{'1': 'Alice'});
  });

  test('8. mixed batch drops the deleted path final and keeps the failed path', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    final idA = _newFileId();
    final idB = _newFileId();
    await c.setAsrEnabled(true);
    final tokenA = await _beginAppTake(c, ble, fileId: idA, sequences: [0, 1]);
    final refA = await _currentRef(c, idA);
    final pathA = await _exportPath(c, idA);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(refA) && !c.recordingView(refA).audioLocked,
      reason: 'pending final A',
    );
    await _until(() => c.canStartRecording, reason: 'ready for take B');
    final tokenB = await _beginAppTake(c, ble, fileId: idB, sequences: [0, 1]);
    final refB = await _currentRef(c, idB);
    final pathB = await _exportPath(c, idB);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(refB) && !c.recordingView(refB).audioLocked,
      reason: 'pending final B',
    );

    Process.runSync('chflags', <String>['uchg', pathB]);
    addTearDown(() {
      if (File(pathB).existsSync()) {
        Process.runSync('chflags', <String>['nouchg', pathB]);
      }
    });
    final result = await c.deleteLocalExports([pathA, pathB]);
    expect(result.deleted, 1);
    expect(result.failed, hasLength(1));
    expect(File(pathA).existsSync(), isFalse);
    expect(File(pathB).existsSync(), isTrue);
    Process.runSync('chflags', <String>['nouchg', pathB]);

    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenA, fileId: idA, text: 'late_a_text'),
    );
    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenB, fileId: idB, text: 'kept_b_text'),
    );
    await _until(() => c.transcriptsByFileId[idB] == 'kept_b_text');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[idA], isNull);
    expect(c.transcriptsByPath[pathA], isNull);
    expect(disk.byFileId[idA], isNull);
    expect(disk.byPath[pathA], isNull);
    expect(c.transcriptsByFileId[idB], 'kept_b_text');
    expect(c.transcriptsByPath[pathB], 'kept_b_text');
    expect(disk.byFileId[idB], 'kept_b_text');
    expect(disk.byPath[pathB], 'kept_b_text');
  });

  test('9. offline commit claiming before delete is refused after the delete', () async {
    final fileId = _newFileId();
    await _root.exportsDir.create(recursive: true);
    final wavPath = p.join(_root.exportsDir.path, '$fileId.wav');
    final wavBytes = wavForOpus(opusFrameBytes);
    File(wavPath).writeAsBytesSync(wavBytes, flush: true);
    final fixedMtime = DateTime.fromMillisecondsSinceEpoch(1792000000000);
    File(wavPath).setLastModifiedSync(fixedMtime);
    expect(File(wavPath).statSync().modified, fixedMtime);

    final uploadStarted = Completer<void>();
    final uploadRelease = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await uploadRelease.future;
        return 'offline_after_delete';
      },
    );
    final asr = _offlineAsr(
      secret: RecordingSecretStore(initial: 'sk-test'),
      http: http,
    );
    addTearDown(asr.dispose);
    final player = _GatedPlayer();
    addTearDown(() {
      player.releaseStop();
      if (!uploadRelease.isCompleted) uploadRelease.complete();
    });
    final store = _newStore();
    final ble = _FakeBle();
    final c = _controller(ble, store, asr, playbackPlayer: player);
    addTearDown(c.dispose);
    c.exportedPaths = <String>[wavPath];
    c.localPathsByFileId[fileId] = wavPath;
    await c.loadAsrSettings();
    expect(c.asrConfigured, isTrue);

    // Playing the export holds delete in `stopPlayback` before the unlink.
    c.playingPath = wavPath;
    final deleteFuture = c.deleteLocalExports([wavPath]);
    final transcribeFuture = c.transcribeLocalExport(wavPath);

    await uploadStarted.future.timeout(const Duration(seconds: 5));
    expect(File(wavPath).existsSync(), isTrue);
    await player.stopEntered.future.timeout(const Duration(seconds: 5));
    player.releaseStop();
    await _until(() => !File(wavPath).existsSync(), reason: 'delete unlinks');
    final result = await deleteFuture;
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);

    // Restore an identical export (same length and mtime) so the in-flight
    // job passes its own change check and reaches the transcript commit.
    File(wavPath).writeAsBytesSync(wavBytes, flush: true);
    File(wavPath).setLastModifiedSync(fixedMtime);
    expect(File(wavPath).statSync().modified, fixedMtime);

    uploadRelease.complete();
    final outcome = await transcribeFuture;
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(
      outcome.message,
      AppL10n.current.errorRecordingNotFoundRefresh,
    );
    expect(c.transcriptsByPath[wavPath], isNull);
    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.asrFinalTokenFor(fileId), isNull);
    expect(disk.byPath[wavPath], isNull);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
    expect(disk.metadata.containsKey('path:$wavPath'), isFalse);
  });

  test('10. same-id survivor keeps accepting a new take final', () async {
    final id = _newFileId();
    await _root.exportsDir.create(recursive: true);
    final opusPath = p.join(_root.exportsDir.path, '$id.opus');
    final survivor = p.join(_root.exportsDir.path, '${id}_old.opus');
    File(opusPath).writeAsBytesSync(List<int>.filled(160, 0x11), flush: true);
    File(survivor).writeAsBytesSync(List<int>.filled(160, 0x22), flush: true);
    final index = ExportProvenanceIndex(enabled: false);
    final fp = LocalFileFingerprint.capture(opusPath, expectedLength: 160)!;
    index.recordVerified(
      path: opusPath,
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 7,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: 'recorder-A',
      bytes: 160,
      modifiedUs: fp.modifiedUs,
      changedUs: fp.changedUs,
      sampleDigest: fp.sampleDigest,
    );
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr, exportProvenance: index);
    addTearDown(c.dispose);
    await c.setAsrEnabled(true);
    c.exportedPaths = <String>[opusPath, survivor];
    c.localPathsByFileId[id] = opusPath;

    final del = await c.deleteLocalExports([opusPath]);
    expect(del.deleted, 1);
    expect(del.failed, isEmpty);
    expect(File(opusPath).existsSync(), isFalse);
    expect(File(survivor).existsSync(), isTrue);

    await _until(() => c.canStartRecording, reason: 'ready for a new take');
    final token = await _beginAppTake(c, ble, fileId: id, sequences: [0, 1]);
    final pathAfter = c.localPathsByFileId[id]!;
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: id,
        text: 'survivor_take_text',
      ),
    );
    await _until(() => c.transcriptsByFileId[id] == 'survivor_take_text');
    await _stopFlow(c, ble);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[id], 'survivor_take_text');
    expect(c.transcriptsByPath[pathAfter], 'survivor_take_text');
    expect(disk.byFileId[id], 'survivor_take_text');
    expect(disk.byPath.containsValue('survivor_take_text'), isTrue);
    expect(c.asrFinalTokenFor(id), token);
  });

  test('14. late final during gated transcript load stays dropped', () async {
    final fileId = _newFileId();
    final path = p.join(_root.exportsDir.path, '$fileId.opus');
    _root.transcriptsFile.parent.createSync(recursive: true);
    _root.transcriptsFile.writeAsStringSync(
      jsonEncode(
        TranscriptStore.encode(
          byPath: <String, String>{path: 'stored_text'},
          byFileId: <int, String>{fileId: 'stored_text'},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
        ),
      ),
      flush: true,
    );
    final gate = Completer<void>();
    TranscriptStore.debugLoadGate = gate;
    addTearDown(() {
      TranscriptStore.debugLoadGate = null;
      if (!gate.isCompleted) gate.complete();
    });

    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr, loadPersistedState: true);
    addTearDown(c.dispose);
    await _until(() => c.localLibraryLoaded, reason: 'local scan settled');
    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
    final ref = await _currentRef(c, fileId);
    final actualPath = await _exportPath(c, fileId);
    expect(actualPath, path);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(ref) && !c.recordingView(ref).audioLocked,
      reason: 'pending final after stop',
    );

    final deleteFuture = c.deleteLocalExports([path]);
    await _until(() => !File(path).existsSync(), reason: 'deleted while load gated');
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: 'late_load_text',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    gate.complete();
    final result = await deleteFuture;
    expect(result.deleted, 1);
    await c.transcriptsReady;
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
    expect(disk.metadata.containsKey('path:$path'), isFalse);
  });

  test('15. preserved draft is not flushed by a post-delete bind edge', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    addTearDown(c.dispose);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final token = asr.startTakeTokens.last;
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: null,
        text: 'preserved_draft',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await c.setAsrEnabled(false);
    expect(c.recording, isTrue);

    // Attribute the unbound token to the id without flushing its preserved
    // draft yet.
    c.handleRecordAnnouncementForTesting(fileId);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await _root.exportsDir.create(recursive: true);
    final path = p.join(_root.exportsDir.path, '$fileId.opus');
    File(path).writeAsBytesSync(_sliceRaw(0), flush: true);
    c.exportedPaths = <String>[path];
    c.localPathsByFileId[fileId] = path;
    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(path).existsSync(), isFalse);

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: fileId,
        path: path,
        bytesReceived: 160,
        takeToken: token,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.asrFinalTokenFor(fileId), isNull);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
  });

  test('16. delete clears translation, alias, segments and metadata', () async {
    final fileId = _newFileId();
    await _root.exportsDir.create(recursive: true);
    final path = p.join(_root.exportsDir.path, '$fileId.opus');
    File(path).writeAsBytesSync(_sliceRaw(0), flush: true);
    _root.transcriptsFile.parent.createSync(recursive: true);
    _root.transcriptsFile.writeAsStringSync(
      jsonEncode(
        TranscriptStore.encode(
          byPath: <String, String>{path: 'stored_text'},
          byFileId: <int, String>{fileId: 'stored_text'},
          aliasesByPath: <String, Map<String, String>>{
            path: <String, String>{'1': 'alias_name'},
          },
          aliasesByFileId: <int, Map<String, String>>{
            fileId: <String, String>{'1': 'alias_name'},
          },
          metadata: <String, TranscriptMetadata>{
            'file:$fileId': const TranscriptMetadata(
              provider: SttProvider.apple,
              sourceLanguage: 'zh-CN',
              revision: 3,
            ),
            'path:$path': const TranscriptMetadata(
              provider: SttProvider.apple,
              sourceLanguage: 'zh-CN',
              revision: 3,
            ),
          },
          translations: <String, RecordingTranslation>{
            'file:$fileId': const RecordingTranslation(
              text: 'translated_text',
              sourceLanguage: 'zh-CN',
              targetLanguage: 'en-US',
              provider: SttProvider.apple,
              sourceRevision: 3,
            ),
          },
          segmentsByPath: <String, List<TranscriptSegment>>{
            path: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 400, text: 'segment_text'),
            ],
          },
          segmentsByFileId: <int, List<TranscriptSegment>>{
            fileId: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 400, text: 'segment_text'),
            ],
          },
        ),
      ),
      flush: true,
    );

    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr, loadPersistedState: true);
    addTearDown(c.dispose);
    await c.transcriptsReady;
    await _until(() => c.localLibraryLoaded, reason: 'local scan settled');
    await _until(
      () => c.localPathsByFileId[fileId] == path,
      reason: 'export listed',
    );
    final ref = RecordingReference(fileId: fileId, path: path);
    expect(c.transcriptForPath(path), 'stored_text');
    expect(c.recordingView(ref).translation?.text, 'translated_text');

    final result = await c.deleteLocalExports([path]);
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.recordingView(ref).translation, isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptSegmentsByPath.containsKey(path), isFalse);
    expect(c.transcriptSegmentsByFileId.containsKey(fileId), isFalse);
    expect(c.speakerAliasesByPath.containsKey(path), isFalse);
    expect(c.speakerAliasesByFileId.containsKey(fileId), isFalse);
    expect(disk.byPath.containsKey(path), isFalse);
    expect(disk.byFileId.containsKey(fileId), isFalse);
    expect(disk.aliasesByPath.containsKey(path), isFalse);
    expect(disk.aliasesByFileId.containsKey(fileId), isFalse);
    expect(disk.translations.containsKey('path:$path'), isFalse);
    expect(disk.translations.containsKey('file:$fileId'), isFalse);
    expect(disk.segmentsByPath.containsKey(path), isFalse);
    expect(disk.segmentsByFileId.containsKey(fileId), isFalse);
    expect(disk.metadata.containsKey('path:$path'), isFalse);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);
  });

  test('17. unknown-order token final is dropped while a floor exists', () async {
    final store = _newStore();
    final ble = _FakeBle();
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    addTearDown(c.dispose);
    final fileId = _newFileId();
    await c.setAsrEnabled(true);
    final token1 = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
    final path = await _exportPath(c, fileId);
    await _stopFlow(c, ble);

    // Supersede the first take for this file id to install a reuse floor.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        path: path,
        bytesReceived: 160,
        finalizeReason: RealtimeStreamState.takeSupersededFinalizeReason,
        takeToken: token1,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // A device token that was only ever journaled (never noted in token
    // order) is attributed to the floored file id when it finishes.
    final unknownToken = -(_newFileId() + 777);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        path: path,
        bytesReceived: 0,
        finalizeReason: 'done',
        takeToken: unknownToken,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: unknownToken,
        fileId: fileId,
        text: 'unknown_order_text',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    expect(c.asrFinalTokenFor(fileId), isNull);
    expect(disk.byFileId[fileId], isNull);
    expect(disk.byPath[path], isNull);
    expect(disk.metadata.containsKey('file:$fileId'), isFalse);

    // Reset the stale device state; a real new take on the same file id has
    // a higher order than the floor and must land.
    c.handleRealtimeStateForTesting(const RealtimeStreamState());
    await _until(() => c.canStartRecording, reason: 'ready for a new take');
    final token2 = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
    final pathAfter = c.localPathsByFileId[fileId]!;
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token2,
        fileId: fileId,
        text: 'new_take_text',
      ),
    );
    await _until(() => c.transcriptsByFileId[fileId] == 'new_take_text');
    await _stopFlow(c, ble);
    await TranscriptStore.debugDrainPendingWrites();
    final disk2 = await TranscriptStore.load();

    expect(c.transcriptsByFileId[fileId], 'new_take_text');
    expect(c.transcriptsByPath[pathAfter], 'new_take_text');
    expect(disk2.byFileId[fileId], 'new_take_text');
    expect(disk2.byPath[pathAfter], 'new_take_text');
    expect(c.asrFinalTokenFor(fileId), token2);
  });
}

void _forceUnlockRoot() {
  try {
    Process.runSync('chflags', <String>['-R', 'nouchg', _root.root.path]);
  } catch (_) {}
}

void _deleteIfExists(File file) {
  try {
    if (file.existsSync()) file.deleteSync();
  } catch (_) {}
}

AsrService _offlineAsr({
  required RecordingSecretStore secret,
  required RecordingHttpClient http,
}) =>
    AsrService.forTesting(
      settingsLoader: () async => _legacyAsrSettings,
      secretStore: secret,
      httpClient: http,
      pcmPort: 0,
      logSink: _discardAsrLog,
    );

void _discardAsrLog(String _) {}

class _GatedPlayer extends AudioPlayer {
  final Completer<void> stopEntered = Completer<void>();
  final Completer<void> _stopRelease = Completer<void>();

  void releaseStop() {
    if (!_stopRelease.isCompleted) _stopRelease.complete();
  }

  @override
  Future<void> stop() async {
    if (!stopEntered.isCompleted) stopEntered.complete();
    await _stopRelease.future;
  }

  @override
  Future<void> dispose() async {}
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
  void startTake(int takeToken, {int? fileId}) => startTakeTokens.add(takeToken);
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
  AudioPlayer? playbackPlayer,
  ExportProvenanceIndex? exportProvenance,
}) {
  final fixedNow = DateTime.now();
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: ble,
    clock: () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    playbackPlayer: playbackPlayer,
    exportProvenance: exportProvenance,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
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

Future<RecordingReference> _currentRef(RecorderController c, int fileId) async {
  await _until(
    () =>
        c.currentRecordingReference != null &&
        c.currentRecordingReference!.fileId == fileId,
    reason: 'current session bound to $fileId',
  );
  return c.currentRecordingReference!;
}

Future<String> _exportPath(RecorderController c, int fileId) async {
  await _until(() => c.localPathsByFileId[fileId] != null);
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
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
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
  List<int> payload = const [],
  Uint8List? raw,
}) =>
    DecodedPacket(
      raw: raw ?? Uint8List(0),
      statusByte: 1,
      cmdType: cmdType,
      cmdId: cmdId,
      payload: Uint8List.fromList(payload),
    );

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;
