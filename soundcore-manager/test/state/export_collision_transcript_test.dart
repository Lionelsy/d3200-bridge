// Same-id offline download collisions and transcript ownership.
//
// A verified BLE download that publishes `<id>.opus` must never dissipate the
// bytes of an existing export of the same id: the old bytes (and the
// transcript state that belongs to them) move to `.quarantine/` before the
// new file appears. Path-keyed transcript state follows the preserved bytes,
// id-keyed state never leaks onto the new recording, and a later delete of
// one version leaves the other version and its transcript intact. Every
// transfer runs against a scripted in-memory BLE wire and an isolated
// temporary root; no device, socket or fixed port is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
int _idSeq = 0;

const String _oldText = 'old recording transcript';
const String _oldAlias = 'legacy alias';
const String _oldSegment = 'old segment';
const String _oldTranslation = 'old translation';
const Duration _oldDuration = Duration(milliseconds: 40);

int _nextId() => 1792000000 + (++_idSeq) * 100;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('export_collision_transcript_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _drainTranscriptWrites();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
    _deleteIfExists(_root.exportsDir);
    for (final path in <String>[
      _root.transcriptsFile.path,
      '${_root.transcriptsFile.path}.tmp',
    ]) {
      _deleteIfExists(File(path));
    }
  });

  tearDown(() async {
    TranscriptStore.debugLoadGate = null;
    _deleteIfExists(_root.exportsDir);
  });

  group('same-id collision and transcript ownership', () {
    test('a colliding download preserves the old bytes and re-keys their '
        'transcript state to the quarantine copy', () async {
      final id = _nextId();
      final oldPath = await _writeExport(
        id,
        bytes: List<int>.filled(320, 0x55),
      );
      final oldBytes = File(oldPath).readAsBytesSync();
      _writeTranscriptsJson(
        _oldTranscriptState(path: oldPath, id: id, text: _oldText),
      );

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = await _controller(ble: ble);
      expect(c.exportedPaths, <String>[oldPath]);
      expect(c.localPathsByFileId[id], oldPath);
      expect(c.transcriptForPath(oldPath), _oldText);
      expect(c.transcriptForFileId(id), _oldText);
      final before = c.recordingView(RecordingReference(fileId: id));
      expect(before.path, oldPath);
      expect(before.text, _oldText);
      expect(before.translation?.text, _oldTranslation);
      c.localDurationForPath(oldPath);
      await _until(
        () => c.localDurationForPath(oldPath) != null,
        reason: 'old Opus duration cached',
      );
      expect(c.localDurationForPath(oldPath), _oldDuration);

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));
      expect(ble.downloads, <int>[id]);

      final newBytes = File(oldPath).readAsBytesSync();
      expect(newBytes, hasLength(160));
      _expectPlainFrame(newBytes);

      final preserved = _quarantineFiles(id, suffix: '.opus');
      expect(
        preserved,
        hasLength(1),
        reason: 'the colliding old export must be preserved in .quarantine',
      );
      final preservedPath = preserved.single.path;
      expect(File(preservedPath).readAsBytesSync(), oldBytes);

      expect(c.transcriptsByPath[preservedPath], _oldText);
      expect(c.transcriptForPath(preservedPath), _oldText);
      expect(c.transcriptsByPath.containsKey(oldPath), isFalse);
      expect(c.transcriptForPath(oldPath), isNull);
      expect(c.transcriptsByFileId.containsKey(id), isFalse);
      expect(c.transcriptForFileId(id), isNull);
      expect(c.speakerAliasesByPath[preservedPath], <String, String>{
        '1': _oldAlias,
      });
      expect(c.speakerAliasesByPath.containsKey(oldPath), isFalse);
      expect(c.speakerAliasesByFileId.containsKey(id), isFalse);
      expect(c.transcriptSegmentsByPath[preservedPath], <TranscriptSegment>[
        TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
      ]);
      expect(c.transcriptSegmentsByPath.containsKey(oldPath), isFalse);
      expect(c.transcriptSegmentsByFileId.containsKey(id), isFalse);
      expect(
        c.localDurationForPath(preservedPath),
        _oldDuration,
        reason: 'the old duration is re-keyed with the preserved bytes',
      );
      expect(c.localDurationForPath(oldPath), isNull);

      final view = c.recordingView(RecordingReference(fileId: id));
      expect(view.path, oldPath);
      expect(view.text, isEmpty);
      expect(view.translation, isNull);

      expect(c.exportedPaths, <String>[oldPath]);
      expect(c.localPathsByFileId[id], oldPath);
      expect(
        c.exportedPaths.any((path) => path.contains('.quarantine')),
        isFalse,
      );
      _expectProjection(c);

      await _waitForTranscriptState((disk) {
        final byPath = _asMap(disk['byPath']);
        return byPath.containsKey(preservedPath) &&
            !_asMap(disk['byFileId']).containsKey('$id');
      });
      final disk = _readDiskTranscripts();
      final byPath = _asMap(disk['byPath']);
      expect(byPath[preservedPath], _oldText);
      expect(byPath.containsKey(oldPath), isFalse);
      _expectIdKeyedClearedOnDisk(disk, id);
      expect(_asMap(disk['aliasesByPath'])[preservedPath], <String, dynamic>{
        '1': _oldAlias,
      });
      expect(_asMap(disk['aliasesByPath']).containsKey(oldPath), isFalse);
      final segments = _asList(_asMap(disk['segmentsByPath'])[preservedPath]);
      expect(segments, hasLength(1));
      expect(_asMap(segments.single)['text'], _oldSegment);
      expect(_asMap(disk['segmentsByPath']).containsKey(oldPath), isFalse);

      final reloaded = await TranscriptStore.load();
      expect(
        reloaded.byFileId.containsKey(id),
        isFalse,
        reason: 'the cleared id-keyed entry stays gone after a reload',
      );
      expect(reloaded.byPath[preservedPath], _oldText);
      expect(reloaded.byPath.containsKey(oldPath), isFalse);
      expect(reloaded.metadata.containsKey('file:$id'), isFalse);
      expect(reloaded.translations.containsKey('file:$id'), isFalse);
      expect(
        reloaded.segmentsByPath[preservedPath]
            ?.map((segment) => segment.text)
            .toList(),
        <String>[_oldSegment],
      );
    });

    test(
      'a longer verified download also preserves a shorter different-content '
      'old export',
      () async {
        final id = _nextId();
        final oldPath = await _writeExport(
          id,
          bytes: List<int>.filled(160, 0x11),
        );
        final oldBytes = File(oldPath).readAsBytesSync();
        _writeTranscriptsJson(
          _oldTranscriptState(path: oldPath, id: id, text: _oldText),
        );

        final ble = _ScriptedBle()..responseFrames = 2;
        addTearDown(ble.dispose);
        final c = await _controller(ble: ble);
        expect(c.localPathsByFileId[id], oldPath);

        await c.downloadFileOverBle(
          OfflineFileEntry(fileId: id, sizeBytes: 40),
        );
        expect(ble.downloads, <int>[id]);

        final newBytes = File(oldPath).readAsBytesSync();
        expect(newBytes, hasLength(320));
        _expectPlainFrame(newBytes);

        final preserved = _quarantineFiles(id, suffix: '.opus');
        expect(
          preserved,
          hasLength(1),
          reason:
              'a shorter old export of the same id is different content and '
              'must be preserved before publishing',
        );
        final preservedPath = preserved.single.path;
        expect(File(preservedPath).readAsBytesSync(), oldBytes);
        expect(c.transcriptsByPath[preservedPath], _oldText);
        expect(c.transcriptsByPath.containsKey(oldPath), isFalse);
        expect(c.transcriptsByFileId.containsKey(id), isFalse);
        expect(c.transcriptForFileId(id), isNull);
        expect(c.exportedPaths, <String>[oldPath]);
        _expectProjection(c);
      },
    );

    test('a new download without an existing Opus preserves the companion WAV '
        'and moves its path state to the preserved file', () async {
      final id = _nextId();
      final wavPath = await _writeExport(
        id,
        suffix: '.wav',
        bytes: _wavForOpus(320),
      );
      final wavBytes = File(wavPath).readAsBytesSync();
      final newOpusPath = p.join(_root.exportsDir.path, '$id.opus');
      _writeTranscriptsJson(
        _oldTranscriptState(path: wavPath, id: id, text: _oldText),
      );

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = await _controller(ble: ble);
      expect(c.exportedPaths, <String>[wavPath]);
      expect(c.localPathsByFileId[id], wavPath);
      expect(c.transcriptForPath(wavPath), _oldText);
      c.localDurationForPath(wavPath);
      await _until(
        () => c.localDurationForPath(wavPath) != null,
        reason: 'old WAV duration cached',
      );
      final oldDuration = c.localDurationForPath(wavPath);
      expect(oldDuration, _oldDuration);
      final before = c.recordingView(RecordingReference(fileId: id));
      expect(before.path, wavPath);
      expect(before.text, _oldText);
      expect(before.translation?.text, _oldTranslation);

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));
      expect(ble.downloads, <int>[id]);

      expect(File(newOpusPath).existsSync(), isTrue);
      final newBytes = File(newOpusPath).readAsBytesSync();
      expect(newBytes, hasLength(160));
      _expectPlainFrame(newBytes);

      expect(
        File(wavPath).existsSync(),
        isFalse,
        reason: 'the previous recording companion WAV must move away',
      );
      final preserved = _quarantineFiles(id, suffix: '.wav');
      expect(
        preserved,
        hasLength(1),
        reason: 'the companion WAV must be preserved, never deleted',
      );
      final preservedWav = preserved.single.path;
      expect(File(preservedWav).readAsBytesSync(), wavBytes);

      expect(c.transcriptsByPath[preservedWav], _oldText);
      expect(c.transcriptForPath(preservedWav), _oldText);
      expect(c.transcriptsByPath.containsKey(wavPath), isFalse);
      expect(c.transcriptsByPath.containsKey(newOpusPath), isFalse);
      expect(c.transcriptsByFileId.containsKey(id), isFalse);
      expect(c.transcriptForFileId(id), isNull);
      expect(c.speakerAliasesByPath[preservedWav], <String, String>{
        '1': _oldAlias,
      });
      expect(c.speakerAliasesByPath.containsKey(wavPath), isFalse);
      expect(c.speakerAliasesByFileId.containsKey(id), isFalse);
      expect(c.transcriptSegmentsByPath[preservedWav], <TranscriptSegment>[
        TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
      ]);
      expect(c.transcriptSegmentsByPath.containsKey(wavPath), isFalse);
      expect(c.transcriptSegmentsByFileId.containsKey(id), isFalse);
      expect(
        c.localDurationForPath(preservedWav),
        oldDuration,
        reason: 'the WAV duration is re-keyed with the preserved file',
      );
      expect(c.localDurationForPath(wavPath), isNull);

      final view = c.recordingView(RecordingReference(fileId: id));
      expect(view.path, newOpusPath);
      expect(view.text, isEmpty);
      expect(view.translation, isNull);

      expect(c.exportedPaths, <String>[newOpusPath]);
      expect(c.localPathsByFileId[id], newOpusPath);
      expect(
        c.exportedPaths.any((path) => path.contains('.quarantine')),
        isFalse,
      );
      _expectProjection(c);

      await _waitForTranscriptState((disk) {
        final byPath = _asMap(disk['byPath']);
        return byPath.containsKey(preservedWav) &&
            !_asMap(disk['byFileId']).containsKey('$id');
      });
      final disk = _readDiskTranscripts();
      final byPath = _asMap(disk['byPath']);
      expect(byPath[preservedWav], _oldText);
      expect(byPath.containsKey(wavPath), isFalse);
      expect(byPath.containsKey(newOpusPath), isFalse);
      _expectIdKeyedClearedOnDisk(disk, id);
      expect(_asMap(disk['aliasesByPath'])[preservedWav], <String, dynamic>{
        '1': _oldAlias,
      });
      expect(_asMap(disk['aliasesByPath']).containsKey(wavPath), isFalse);
      final segments = _asList(_asMap(disk['segmentsByPath'])[preservedWav]);
      expect(segments, hasLength(1));
      expect(_asMap(segments.single)['text'], _oldSegment);
      expect(_asMap(disk['segmentsByPath']).containsKey(wavPath), isFalse);

      final reloaded = await TranscriptStore.load();
      expect(
        reloaded.byFileId.containsKey(id),
        isFalse,
        reason: 'the cleared id-keyed entry stays gone after a reload',
      );
      expect(reloaded.byPath[preservedWav], _oldText);
      expect(reloaded.byPath.containsKey(newOpusPath), isFalse);
      expect(reloaded.translations.containsKey('file:$id'), isFalse);
    });

    test(
      'a new download under a reused id hides the old id-keyed transcript '
      'from the new row while the renamed file keeps it, also after a restart',
      () async {
        final id = _nextId();
        final oldPath = await _writeExport(
          id,
          suffix: '_old.opus',
          bytes: List<int>.filled(320, 0x55),
        );
        final oldBytes = File(oldPath).readAsBytesSync();
        final newPath = p.join(_root.exportsDir.path, '$id.opus');
        _writeTranscriptsJson(
          _oldTranscriptState(path: oldPath, id: id, text: _oldText),
        );

        final ble = _ScriptedBle()..responseFrames = 1;
        addTearDown(ble.dispose);
        final c1 = await _controller(ble: ble);
        expect(c1.localPathsByFileId[id], oldPath);
        expect(c1.transcriptForPath(oldPath), _oldText);
        expect(c1.transcriptForFileId(id), _oldText);
        expect(
          c1.recordingView(RecordingReference(fileId: id)).translation?.text,
          _oldTranslation,
        );

        await c1.downloadFileOverBle(
          OfflineFileEntry(fileId: id, sizeBytes: 20),
        );
        expect(ble.downloads, <int>[id]);

        expect(
          File(oldPath).readAsBytesSync(),
          oldBytes,
          reason: 'a renamed older file is neither overwritten nor moved',
        );
        final newBytes = File(newPath).readAsBytesSync();
        expect(newBytes, hasLength(160));
        _expectPlainFrame(newBytes);

        expect(
          c1.localPathsByFileId[id],
          newPath,
          reason: 'the verified download becomes the row of the id',
        );
        expect(c1.exportedPaths, <String>[newPath]);
        expect(c1.transcriptsByPath[oldPath], _oldText);
        expect(c1.transcriptsByPath.containsKey(newPath), isFalse);
        expect(c1.transcriptsByFileId.containsKey(id), isFalse);
        expect(c1.transcriptForFileId(id), isNull);
        expect(c1.speakerAliasesByPath[oldPath], <String, String>{
          '1': _oldAlias,
        });
        expect(c1.speakerAliasesByFileId.containsKey(id), isFalse);
        final view = c1.recordingView(RecordingReference(fileId: id));
        expect(view.path, newPath);
        expect(view.text, isEmpty);
        expect(view.translation, isNull);
        _expectProjection(c1);

        await _waitForTranscriptState((disk) {
          final byPath = _asMap(disk['byPath']);
          return byPath.containsKey(oldPath) &&
              !_asMap(disk['byFileId']).containsKey('$id');
        });
        final disk = _readDiskTranscripts();
        expect(_asMap(disk['byPath'])[oldPath], _oldText);
        expect(_asMap(disk['byPath']).containsKey(newPath), isFalse);
        _expectIdKeyedClearedOnDisk(disk, id);
        final reloaded = await TranscriptStore.load();
        expect(reloaded.byFileId.containsKey(id), isFalse);
        expect(reloaded.byPath[oldPath], _oldText);
        expect(reloaded.byPath.containsKey(newPath), isFalse);

        await _waitForProvenance(<String>[newPath]);
        c1.dispose();
        final ble2 = _ScriptedBle();
        addTearDown(ble2.dispose);
        final c2 = await _controller(ble: ble2);
        expect(
          c2.localPathsByFileId[id],
          newPath,
          reason: 'the preferred row survives a restart',
        );
        expect(c2.exportedPaths, <String>[newPath]);
        expect(c2.recordingView(RecordingReference(fileId: id)).path, newPath);
        expect(c2.transcriptForPath(oldPath), _oldText);
        expect(c2.transcriptForPath(newPath), isNull);
        expect(c2.transcriptForFileId(id), isNull);
        _expectProjection(c2);
      },
    );

    test(
      'deleting the newly verified export keeps the renamed older file and '
      'its transcript while two legacy siblings still delete together',
      () async {
        final idOld = _nextId();
        final idLegacy = _nextId();
        final oldPath = await _writeExport(
          idOld,
          suffix: '_old.opus',
          bytes: List<int>.filled(320, 0x55),
        );
        final oldBytes = File(oldPath).readAsBytesSync();
        final newPath = p.join(_root.exportsDir.path, '$idOld.opus');
        final legacyCanonical = await _writeExport(
          idLegacy,
          bytes: List<int>.filled(160, 0x11),
        );
        final legacyOld = p.join(_root.exportsDir.path, '${idLegacy}_old.opus');
        File(legacyOld)
            .writeAsBytesSync(List<int>.filled(160, 0x22), flush: true);
        _writeTranscriptsJson(
          TranscriptStore.encode(
            byPath: <String, String>{
              oldPath: _oldText,
              legacyCanonical: 'legacy transcript',
            },
            byFileId: <int, String>{
              idOld: _oldText,
              idLegacy: 'legacy transcript',
            },
            aliasesByPath: const <String, Map<String, String>>{},
            aliasesByFileId: const <int, Map<String, String>>{},
          ),
        );

        final ble = _ScriptedBle()..responseFrames = 1;
        addTearDown(ble.dispose);
        final c = await _controller(ble: ble);
        expect(
          c.localPathsByFileId[idLegacy],
          legacyOld,
          reason: 'the wider name is the historical preferred row',
        );
        expect(c.localPathsByFileId[idOld], oldPath);

        await c.downloadFileOverBle(
          OfflineFileEntry(fileId: idOld, sizeBytes: 20),
        );
        expect(ble.downloads, <int>[idOld]);
        expect(c.localPathsByFileId[idOld], newPath);
        expect(c.transcriptForPath(oldPath), _oldText);

        // Two siblings of one legacy recording keep today's semantics:
        // deleting one removes both.
        final legacyResult = await c.deleteLocalExports(<String>[legacyOld]);
        expect(legacyResult.deleted, 1);
        expect(legacyResult.failed, isEmpty);
        expect(File(legacyOld).existsSync(), isFalse);
        expect(File(legacyCanonical).existsSync(), isFalse);
        expect(
          c.exportedPaths.where(
            (path) => ExportCatalog.fileIdFromPath(path) == idLegacy,
          ),
          isEmpty,
        );
        expect(c.localPathsByFileId.containsKey(idLegacy), isFalse);

        // The recorded new export and the unrecorded renamed sibling are
        // different recordings: deleting one leaves the other and its
        // transcript.
        final result = await c.deleteLocalExports(<String>[newPath]);
        expect(result.deleted, 1);
        expect(result.failed, isEmpty);
        expect(File(newPath).existsSync(), isFalse);
        expect(
          File(oldPath).existsSync(),
          isTrue,
          reason: 'deleting the new export must not delete the renamed sibling',
        );
        expect(
          File(oldPath).readAsBytesSync(),
          oldBytes,
          reason: 'the surviving sibling is byte-identical',
        );
        expect(c.exportedPaths, <String>[
          oldPath,
        ], reason: 'the surviving sibling becomes the row of the id');
        expect(c.localPathsByFileId[idOld], oldPath);
        expect(c.transcriptForPath(oldPath), _oldText);
        expect(c.transcriptsByPath[oldPath], _oldText);
        final view = c.recordingView(RecordingReference(fileId: idOld));
        expect(view.path, oldPath);
        expect(view.text, _oldText);
        _expectProjection(c);
      },
    );

    test('deleting the renamed older sibling leaves the newly verified export '
        'and its bytes intact', () async {
      final id = _nextId();
      final oldPath = await _writeExport(
        id,
        suffix: '_old.opus',
        bytes: List<int>.filled(320, 0x55),
      );
      final newPath = p.join(_root.exportsDir.path, '$id.opus');
      _writeTranscriptsJson(
        _oldTranscriptState(path: oldPath, id: id, text: _oldText),
      );

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = await _controller(ble: ble);
      expect(c.localPathsByFileId[id], oldPath);

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));
      final newBytes = File(newPath).readAsBytesSync();
      expect(newBytes, hasLength(160));
      expect(c.localPathsByFileId[id], newPath);
      expect(c.transcriptsByPath[oldPath], _oldText);

      final result = await c.deleteLocalExports(<String>[oldPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(oldPath).existsSync(), isFalse);
      expect(
        File(newPath).existsSync(),
        isTrue,
        reason: 'deleting the older sibling must not delete the new export',
      );
      expect(
        File(newPath).readAsBytesSync(),
        newBytes,
        reason: 'the new export is byte-identical',
      );
      expect(c.exportedPaths, <String>[newPath]);
      expect(c.localPathsByFileId[id], newPath);
      expect(c.transcriptForPath(oldPath), isNull);
      expect(c.transcriptsByPath.containsKey(oldPath), isFalse);
      expect(c.transcriptForPath(newPath), isNull);
      expect(c.transcriptForFileId(id), isNull);
      final view = c.recordingView(RecordingReference(fileId: id));
      expect(view.path, newPath);
      expect(view.text, isEmpty);
      _expectProjection(c);
    });

    test('a symlink at the export target fails the download without touching '
        'the linked bytes or transcripts', () async {
      final id = _nextId();
      await _root.exportsDir.create(recursive: true);
      final linkPath = p.join(_root.exportsDir.path, '$id.opus');
      final partPath = '$linkPath.part';
      final outsidePath = p.join(_root.root.path, 'outside-target-$id.opus');
      final oldBytes = List<int>.filled(320, 0x55);
      File(outsidePath).writeAsBytesSync(oldBytes, flush: true);
      Link(linkPath).createSync(outsidePath);
      expect(FileSystemEntity.isLinkSync(linkPath), isTrue);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: <String, String>{linkPath: 'linked transcript'},
          byFileId: <int, String>{id: 'linked transcript'},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
        ),
      );

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = await _controller(ble: ble);
      expect(c.exportedPaths, isEmpty);
      expect(c.transcriptForPath(linkPath), 'linked transcript');
      expect(c.transcriptForFileId(id), 'linked transcript');

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));
      expect(
        ble.downloads,
        <int>[id],
        reason:
            'the pull is attempted; the link is never treated as a '
            'complete local copy',
      );

      expect(
        FileSystemEntity.isLinkSync(linkPath),
        isTrue,
        reason: 'a symlink target is unsafe and must not be replaced',
      );
      expect(
        File(outsidePath).readAsBytesSync(),
        oldBytes,
        reason: 'the linked file is untouched',
      );
      expect(File(linkPath).readAsBytesSync(), oldBytes);
      expect(
        c.errorMessage,
        isNotNull,
        reason: 'the download must be reported as failed',
      );
      expect(c.downloadingFileId, isNull);
      expect(
        File(partPath).existsSync(),
        isTrue,
        reason: 'the staged bytes are kept for diagnosis',
      );
      final staged = File(partPath).readAsBytesSync();
      expect(staged, hasLength(160));
      _expectPlainFrame(staged);

      expect(c.exportedPaths, isEmpty);
      expect(c.localPathsByFileId.containsKey(id), isFalse);
      expect(c.transcriptsByPath[linkPath], 'linked transcript');
      expect(c.transcriptsByFileId[id], 'linked transcript');
      expect(c.transcriptForPath(linkPath), 'linked transcript');
      expect(
        c.recordingView(RecordingReference(path: linkPath)).text,
        'linked transcript',
      );
    });

    test(
      'deleting a recorded export keeps the id-keyed state for a surviving '
      'unrecorded sibling of the same id',
      () async {
        final id = _nextId();
        final opusPath = await _writeExport(
          id,
          bytes: List<int>.filled(160, 0x11),
        );
        final legacyPath = await _writeExport(
          id,
          suffix: '_old.opus',
          bytes: List<int>.filled(160, 0x22),
        );
        final legacyBytes = File(legacyPath).readAsBytesSync();
        _writeTranscriptsJson(
          _oldTranscriptState(path: legacyPath, id: id, text: _oldText),
        );
        final markerStore = WavCleanupMarkerStore(_root.exportsDir);
        final markerFingerprint = await WavCleanup.readOpusFingerprint(
          File(opusPath),
        );
        expect(
          await markerStore.write(
            WavCleanupMarker(
              fileId: id,
              fingerprint: markerFingerprint!,
              wavLabel: 'kept label',
            ),
          ),
          isTrue,
        );

        final index = ExportProvenanceIndex(enabled: false);
        final opusFp = LocalFileFingerprint.capture(
          opusPath,
          expectedLength: 160,
        )!;
        index.recordVerified(
          path: opusPath,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: 7,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: 'recorder-A',
          bytes: 160,
          modifiedUs: opusFp.modifiedUs,
          changedUs: opusFp.changedUs,
          sampleDigest: opusFp.sampleDigest,
        );

        final ble = _ScriptedBle();
        addTearDown(ble.dispose);
        final c = await _controller(ble: ble, exportProvenance: index);
        expect(c.localPathsByFileId[id], opusPath);
        expect(c.transcriptForFileId(id), _oldText);
        expect(c.transcriptForPath(legacyPath), _oldText);

        final result = await c.deleteLocalExports(<String>[opusPath]);
        expect(result.deleted, 1);
        expect(result.failed, isEmpty);
        expect(File(opusPath).existsSync(), isFalse);
        expect(File(legacyPath).readAsBytesSync(), legacyBytes);
        expect(c.exportedPaths, <String>[legacyPath]);
        expect(c.localPathsByFileId[id], legacyPath);

        // The selected export was recorded (identity 7) while the surviving
        // sibling is legacy/unrecorded: they are different recordings, so the
        // id-keyed state must stay for the survivor.
        expect(c.transcriptsByFileId[id], _oldText);
        expect(c.transcriptSegmentsByFileId[id], hasLength(1));
        expect(c.speakerAliasesByFileId[id], <String, String>{'1': _oldAlias});
        expect(c.transcriptsByPath[legacyPath], _oldText);
        final view = c.recordingView(RecordingReference(fileId: id));
        expect(view.path, legacyPath);
        expect(view.text, _oldText);
        expect(view.translation?.text, _oldTranslation);

        await _waitForTranscriptState((disk) {
          return _asMap(disk['translations']).containsKey('file:$id');
        });
        final disk = _readDiskTranscripts();
        expect(_asMap(disk['byFileId'])['$id'], _oldText);
        expect(_asList(_asMap(disk['segmentsByFileId'])['$id']), hasLength(1));
        expect(_asMap(_asMap(disk['aliasesByFileId'])['$id']), <String, dynamic>{
          '1': _oldAlias,
        });
        expect(_asMap(disk['metadata']).containsKey('file:$id'), isTrue);
        expect(_asMap(disk['translations']).containsKey('file:$id'), isTrue);
        expect(
          await markerStore.read(id),
          isNotNull,
          reason: 'the WAV cleanup marker must stay while a same-id recording '
              'survives',
        );
      },
    );

    test(
      'deleting a recorded export clears the id-keyed state when the surviving '
      'sibling belongs to the same recorded identity',
      () async {
        final id = _nextId();
        final opusPath = await _writeExport(
          id,
          bytes: List<int>.filled(160, 0x11),
        );
        // The same-identity sibling lives outside the exports directory the
        // delete lists, so it survives the batch as a catalogue row.
        final survivorDir = Directory(
          p.join(_root.root.path, 'same-identity-$id'),
        )..createSync(recursive: true);
        final survivorPath = p.join(survivorDir.path, '${id}_old.opus');
        File(
          survivorPath,
        ).writeAsBytesSync(List<int>.filled(160, 0x22), flush: true);
        _writeTranscriptsJson(
          _oldTranscriptState(path: survivorPath, id: id, text: _oldText),
        );
        final markerStore = WavCleanupMarkerStore(_root.exportsDir);
        final markerFingerprint = await WavCleanup.readOpusFingerprint(
          File(opusPath),
        );
        expect(
          await markerStore.write(
            WavCleanupMarker(
              fileId: id,
              fingerprint: markerFingerprint!,
              wavLabel: 'stale label',
            ),
          ),
          isTrue,
        );

        final index = ExportProvenanceIndex(enabled: false);
        final opusFp = LocalFileFingerprint.capture(
          opusPath,
          expectedLength: 160,
        )!;
        index.recordVerified(
          path: opusPath,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: 7,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: 'recorder-A',
          bytes: 160,
          modifiedUs: opusFp.modifiedUs,
          changedUs: opusFp.changedUs,
          sampleDigest: opusFp.sampleDigest,
        );

        final ble = _ScriptedBle();
        addTearDown(ble.dispose);
        final c = await _controller(ble: ble, exportProvenance: index);
        // The startup scan prunes records of paths outside the exports
        // directory, so the moved sibling is recorded after it settles.
        final survivorFp = LocalFileFingerprint.capture(
          survivorPath,
          expectedLength: 160,
        )!;
        index.recordVerified(
          path: survivorPath,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: 7,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: 'recorder-A',
          bytes: 160,
          modifiedUs: survivorFp.modifiedUs,
          changedUs: survivorFp.changedUs,
          sampleDigest: survivorFp.sampleDigest,
        );
        c.exportedPaths = <String>[opusPath, survivorPath];
        c.localPathsByFileId[id] = opusPath;
        expect(c.transcriptForFileId(id), _oldText);

        final result = await c.deleteLocalExports(<String>[opusPath]);
        expect(result.deleted, 1);
        expect(result.failed, isEmpty);
        expect(File(opusPath).existsSync(), isFalse);
        expect(File(survivorPath).existsSync(), isTrue);

        // Both paths belong to the same recording (identity 7): no different
        // recording survives, so the id-keyed state must be cleared.
        expect(c.transcriptsByFileId.containsKey(id), isFalse);
        expect(c.transcriptSegmentsByFileId.containsKey(id), isFalse);
        expect(c.speakerAliasesByFileId.containsKey(id), isFalse);
        // The survivor's own path-keyed state is not a delete target.
        expect(c.transcriptsByPath[survivorPath], _oldText);
        expect(
          c.recordingView(RecordingReference(fileId: id)).translation,
          isNull,
        );

        await _drainTranscriptWrites();
        final disk = _readDiskTranscripts();
        _expectIdKeyedClearedOnDisk(disk, id);
        expect(await markerStore.read(id), isNull);
      },
    );

    test(
      'a colliding download during the startup transcript load re-keys the '
      'old path-keyed state to the preserved copy',
      () async {
        final id = _nextId();
        final oldPath = await _writeExport(
          id,
          bytes: List<int>.filled(320, 0x55),
        );
        final oldBytes = File(oldPath).readAsBytesSync();
        _writeTranscriptsJson(
          TranscriptStore.encode(
            byPath: <String, String>{oldPath: _oldText},
            byFileId: <int, String>{id: _oldText},
            aliasesByPath: <String, Map<String, String>>{
              oldPath: <String, String>{'1': _oldAlias},
            },
            aliasesByFileId: <int, Map<String, String>>{
              id: <String, String>{'1': _oldAlias},
            },
            metadata: <String, TranscriptMetadata>{
              'file:$id': const TranscriptMetadata(
                provider: SttProvider.apple,
                sourceLanguage: 'zh-CN',
                revision: 3,
              ),
              'path:$oldPath': const TranscriptMetadata(
                provider: SttProvider.apple,
                sourceLanguage: 'zh-CN',
                revision: 3,
              ),
            },
            translations: <String, RecordingTranslation>{
              'file:$id': const RecordingTranslation(
                text: _oldTranslation,
                sourceLanguage: 'zh-CN',
                targetLanguage: 'en-US',
                provider: SttProvider.apple,
                sourceRevision: 3,
              ),
              'path:$oldPath': const RecordingTranslation(
                text: _oldTranslation,
                sourceLanguage: 'zh-CN',
                targetLanguage: 'en-US',
                provider: SttProvider.apple,
                sourceRevision: 3,
              ),
            },
            segmentsByPath: <String, List<TranscriptSegment>>{
              oldPath: <TranscriptSegment>[
                TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
              ],
            },
            segmentsByFileId: <int, List<TranscriptSegment>>{
              id: <TranscriptSegment>[
                TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
              ],
            },
          ),
        );

        final gate = Completer<void>();
        TranscriptStore.debugLoadGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          TranscriptStore.debugLoadGate = null;
        });

        final ble = _ScriptedBle()..responseFrames = 1;
        addTearDown(ble.dispose);
        final c = await _controller(ble: ble, awaitTranscripts: false);
        expect(
          c.transcriptsReady,
          isA<Future<void>>(),
          reason: 'the startup transcript load is still pending',
        );

        await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));
        final preserved = _quarantineFiles(id, suffix: '.opus');
        expect(preserved, hasLength(1));
        final preservedPath = preserved.single.path;
        expect(File(preservedPath).readAsBytesSync(), oldBytes);

        gate.complete();
        await c.transcriptsReady;
        await _waitForTranscriptState((disk) {
          final byPath = _asMap(disk['byPath']);
          return byPath.containsKey(preservedPath) &&
              !_asMap(disk['byFileId']).containsKey('$id');
        });

        // Every path-keyed entry follows the moved bytes to the preserved copy.
        expect(c.transcriptForPath(preservedPath), _oldText);
        expect(c.speakerAliasesByPath[preservedPath], <String, String>{
          '1': _oldAlias,
        });
        expect(c.transcriptSegmentsByPath[preservedPath], hasLength(1));
        expect(c.transcriptsByPath.containsKey(oldPath), isFalse);
        expect(c.speakerAliasesByPath.containsKey(oldPath), isFalse);
        expect(c.transcriptSegmentsByPath.containsKey(oldPath), isFalse);
        // The id now names the new recording.
        expect(c.transcriptsByFileId.containsKey(id), isFalse);
        expect(c.speakerAliasesByFileId.containsKey(id), isFalse);
        expect(c.transcriptSegmentsByFileId.containsKey(id), isFalse);

        final disk = _readDiskTranscripts();
        expect(_asMap(disk['byPath'])[preservedPath], _oldText);
        expect(_asMap(disk['byPath']).containsKey(oldPath), isFalse);
        expect(_asMap(disk['aliasesByPath'])[preservedPath], <String, dynamic>{
          '1': _oldAlias,
        });
        expect(
          _asList(_asMap(disk['segmentsByPath'])[preservedPath]),
          hasLength(1),
        );
        expect(
          _asMap(disk['metadata']).containsKey('path:$preservedPath'),
          isTrue,
        );
        expect(_asMap(disk['metadata']).containsKey('path:$oldPath'), isFalse);
        expect(
          _asMap(disk['translations']).containsKey('path:$preservedPath'),
          isTrue,
        );
        expect(
          _asMap(disk['translations']).containsKey('path:$oldPath'),
          isFalse,
        );
        _expectIdKeyedClearedOnDisk(disk, id);
      },
    );
  });
}

Map<String, dynamic> _oldTranscriptState({
  required String path,
  required int id,
  required String text,
}) {
  return TranscriptStore.encode(
    byPath: <String, String>{path: text},
    byFileId: <int, String>{id: text},
    aliasesByPath: <String, Map<String, String>>{
      path: <String, String>{'1': _oldAlias},
    },
    aliasesByFileId: <int, Map<String, String>>{
      id: <String, String>{'1': _oldAlias},
    },
    metadata: <String, TranscriptMetadata>{
      'file:$id': const TranscriptMetadata(
        provider: SttProvider.apple,
        sourceLanguage: 'zh-CN',
        revision: 3,
      ),
    },
    translations: <String, RecordingTranslation>{
      'file:$id': const RecordingTranslation(
        text: _oldTranslation,
        sourceLanguage: 'zh-CN',
        targetLanguage: 'en-US',
        provider: SttProvider.apple,
        sourceRevision: 3,
      ),
    },
    segmentsByPath: <String, List<TranscriptSegment>>{
      path: <TranscriptSegment>[
        TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
      ],
    },
    segmentsByFileId: <int, List<TranscriptSegment>>{
      id: <TranscriptSegment>[
        TranscriptSegment(startMs: 0, endMs: 400, text: _oldSegment),
      ],
    },
  );
}

Future<RecorderController> _controller({
  required _ScriptedBle ble,
  ExportProvenanceIndex? exportProvenance,
  bool awaitTranscripts = true,
}) async {
  final c = RecorderController(
    loadPersistedState: true,
    ble: ble,
    wifi: _SilentWifi(),
    exportProvenance: exportProvenance,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c
    ..connected = true
    ..encryptReady = true
    ..bound = true
    ..phase = AppPhase.ready;
  addTearDown(c.dispose);
  if (awaitTranscripts) await c.transcriptsReady;
  await _until(() => c.settingsReady, reason: 'settings loaded');
  await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
  c.autoRealtime = false;
  return c;
}

Future<String> _writeExport(
  int id, {
  required List<int> bytes,
  String suffix = '.opus',
}) async {
  await _root.exportsDir.create(recursive: true);
  final path = p.join(_root.exportsDir.path, '$id$suffix');
  await File(path).writeAsBytes(bytes, flush: true);
  return path;
}

void _writeTranscriptsJson(Map<String, dynamic> data) {
  final file = _root.transcriptsFile;
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data), flush: true);
}

Map<String, dynamic> _readDiskTranscripts() {
  final file = _root.transcriptsFile;
  if (!file.existsSync()) return <String, dynamic>{};
  final raw = file.readAsStringSync();
  if (raw.trim().isEmpty) return <String, dynamic>{};
  final decoded = jsonDecode(raw);
  if (decoded is Map<String, dynamic>) return decoded;
  return <String, dynamic>{};
}

Map<dynamic, dynamic> _asMap(Object? value) =>
    value is Map ? value : const <dynamic, dynamic>{};

List<dynamic> _asList(Object? value) =>
    value is List ? value : const <dynamic>[];

void _expectIdKeyedClearedOnDisk(Map<String, dynamic> disk, int id) {
  expect(
    _asMap(disk['byFileId']).containsKey('$id'),
    isFalse,
    reason: 'the id-keyed transcript must stay cleared on disk',
  );
  expect(
    _asMap(disk['aliasesByFileId']).containsKey('$id'),
    isFalse,
    reason: 'the id-keyed speaker aliases must stay cleared on disk',
  );
  expect(
    _asMap(disk['segmentsByFileId']).containsKey('$id'),
    isFalse,
    reason: 'the id-keyed segments must stay cleared on disk',
  );
  expect(
    _asMap(disk['metadata']).containsKey('file:$id'),
    isFalse,
    reason: 'the id-keyed metadata must not describe the new recording',
  );
  expect(
    _asMap(disk['translations']).containsKey('file:$id'),
    isFalse,
    reason: 'the id-keyed translation must not describe the new recording',
  );
}

Future<void> _waitForTranscriptState(
  bool Function(Map<String, dynamic> disk) ready, {
  Duration timeout = const Duration(seconds: 1),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    await TranscriptStore.debugDrainPendingWrites();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (ready(_readDiskTranscripts())) return;
    if (DateTime.now().isAfter(deadline)) return;
  }
}

Future<void> _drainTranscriptWrites() async {
  for (var i = 0; i < 10; i++) {
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _waitForProvenance(
  List<String> paths, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final file = await AppPaths.supportFile('export_provenance.json');
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final text = file.existsSync() ? file.readAsStringSync() : '';
    if (paths.every(text.contains)) return;
    if (DateTime.now().isAfter(deadline)) {
      fail('export provenance was not persisted for ${paths.join(', ')}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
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

List<File> _quarantineFiles(int id, {String? suffix}) {
  final dir = Directory(p.join(_root.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const <File>[];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    if (!name.startsWith('$id.quarantined-')) return false;
    if (name.endsWith('.key.json')) return false;
    if (suffix != null && !name.endsWith(suffix)) return false;
    return true;
  }).toList();
}

void _expectProjection(RecorderController c) {
  final expected = <int, String>{};
  for (final path in c.exportedPaths) {
    final id = ExportCatalog.fileIdFromPath(path);
    if (id != null) expected[id] = path;
  }
  expect(
    c.localPathsByFileId,
    expected,
    reason:
        'localPathsByFileId must be the exact {fileId: path} projection of '
        'the sorted exportedPaths',
  );
}

void _deleteIfExists(FileSystemEntity entity) {
  try {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.directory) {
      Directory(entity.path).deleteSync(recursive: true);
    } else {
      File(entity.path).deleteSync();
    }
  } catch (_) {}
}

const int _opusFrameBytes = 160;
const int _pcmBytesPerOpusFrame = 1920;

/// A synthetic 48 kHz mono 16-bit WAV whose duration matches [opusBytes] of
/// raw Opus frames (20 ms per 160 B frame).
Uint8List _wavForOpus(int opusBytes) {
  if (opusBytes <= 0 || opusBytes % _opusFrameBytes != 0) {
    throw ArgumentError.value(opusBytes, 'opusBytes');
  }
  final pcmBytes = (opusBytes ~/ _opusFrameBytes) * _pcmBytesPerOpusFrame;
  final data = ByteData(44 + pcmBytes);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcmBytes, Endian.little);
  return data.buffer.asUint8List();
}

// One 166 B plaintext slice: seq u32 LE, flags, 160 B data, trailing pad.
Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

// Plaintext frame accepted by the short-head path: byte 0 is 0xbc, byte 1
// carries the seq so ordering mistakes are visible.
Uint8List _plainFrame(int seq) {
  final payload = Uint8List(160);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, 160, 0x5a);
  return _sliceFrame(seq, payload);
}

void _expectPlainFrame(Uint8List bytes) {
  expect(bytes.length % 160, 0);
  final frames = bytes.length ~/ 160;
  for (var seq = 0; seq < frames; seq++) {
    final start = seq * 160;
    expect(bytes[start], 0xbc, reason: 'frame $seq lost the plaintext marker');
    expect(
      bytes[start + 1],
      (seq + 1) & 0xFF,
      reason: 'frame $seq is not at its seq*160 offset',
    );
    expect(bytes[start + 159], 0x5a, reason: 'frame $seq is truncated');
  }
}

class _ScriptedBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final List<int> downloads = <int>[];
  int responseFrames = 1;
  bool _closed = false;

  void _emit(int id, Uint8List raw) {
    if (_closed || _packets.isClosed) return;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: id,
        payload: Uint8List(0),
      ),
    );
  }

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length <= 8 ||
        frame[5] != RxCmd.transportType ||
        frame[6] != RxCmd.fileHeadId) {
      return;
    }
    final raw = Uint8List.fromList(frame);
    downloads.add(readU32Le(raw, 13));
    _emit(RxCmd.fileHeadId, Uint8List(10));
    for (var seq = 0; seq < responseFrames; seq++) {
      _emit(RxCmd.fileSliceId, _plainFrame(seq));
    }
    _emit(RxCmd.fileDoneId, Uint8List(10));
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
  }
}

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}
