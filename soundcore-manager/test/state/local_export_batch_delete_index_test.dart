// Batch local delete precheck: the number of directory listings is bounded by
// the number of parent directories, not by the number of selected files, and
// the resolved delete set, refusal classification and safety boundaries match
// the historical per-path rule.
//
// Everything here runs against an isolated temporary root and an in-memory BLE
// stand-in: no device, socket or fixed port is involved. Timing lines are
// printed for the record; no wall-clock threshold is asserted.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/local_export_derivatives.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

late Directory _root;
late Directory _exports;
late _FakeBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = Directory.systemTemp.createTempSync('anker_local_delete_');
    AppPaths.debugRootOverride = _root;
  });

  tearDownAll(() async {
    await _drainStores();
    AppPaths.debugRootOverride = null;
    AppSettingsStore.debugFileOverride = null;
    _restorePermissions();
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    await _drainStores();
    if (_root.existsSync()) {
      for (final entity in _root.listSync()) {
        try {
          entity.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
    final appDir = Directory(p.join(_root.path, AppPaths.appDirName))
      ..createSync(recursive: true);
    _exports = Directory(p.join(appDir.path, 'exports'))..createSync();
    _ble = _FakeBle();
    AppSettingsStore.debugFileOverride = File(
      p.join(appDir.path, 'app_settings.json'),
    );
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() async {
    await _drainStores();
    _restorePermissions();
  });

  // RED: one parent directory must be listed once per delete call no matter
  // how many of its files are selected; the baseline lists it twice per
  // selected file (2K listings instead of one).
  test('batch delete lists each directory once for any selection size',
      () async {
    for (final k in const <int>[10, 100, 300, 600]) {
      final controller = _controller();
      final paths = <String>[];
      final ids = <int>[];
      for (var i = 0; i < k; i++) {
        final id = 1791000000 + k * 1000 + i;
        ids.add(id);
        final path = p.join(_exports.path, '$id.opus');
        File(path).writeAsBytesSync(
          List<int>.filled(160, (i + 1) & 0xff),
          flush: true,
        );
        paths.add(path);
      }
      controller.exportedPaths = List<String>.of(paths);
      for (var i = 0; i < k; i++) {
        controller.localPathsByFileId[ids[i]] = paths[i];
      }
      final listsBefore = controller.exportDirectoryListCountForTesting;
      final watch = Stopwatch()..start();
      final result = await controller.deleteLocalExports(paths);
      watch.stop();
      final listings =
          controller.exportDirectoryListCountForTesting - listsBefore;
      // ignore: avoid_print
      print('timing batch delete k=$k elapsed_ms=${watch.elapsedMilliseconds} '
          'listings=$listings');
      expect(result.deleted, k);
      expect(result.failed, isEmpty);
      expect(
        listings,
        1,
        reason: 'one directory is listed once for $k selected files',
      );
      expect(_exports.listSync(), isEmpty);
      controller.dispose();
    }

    final dirs = <Directory>[];
    for (var d = 0; d < 3; d++) {
      dirs.add(Directory(p.join(_exports.path, 'dir$d'))
        ..createSync(recursive: true));
    }
    final controller = _controller();
    final selected = <String>[];
    var id = 1791900000;
    for (var d = 0; d < 3; d++) {
      for (var i = 0; i < 3; i++) {
        final path = p.join(dirs[d].path, '$id.opus');
        File(path).writeAsBytesSync(
          List<int>.filled(160, d * 10 + i),
          flush: true,
        );
        controller.localPathsByFileId[id] = path;
        selected.add(path);
        id++;
      }
    }
    controller.exportedPaths = List<String>.of(selected);
    final listsBefore = controller.exportDirectoryListCountForTesting;
    final result = await controller.deleteLocalExports(selected);
    final listings =
        controller.exportDirectoryListCountForTesting - listsBefore;
    expect(result.deleted, 9);
    expect(result.failed, isEmpty);
    expect(
      listings,
      3,
      reason: 'each of the three parent directories is listed once',
    );
    for (final dir in dirs) {
      expect(dir.listSync(), isEmpty);
    }
  });

  // LOCK: the grouped precheck resolves the same delete set and catalogue
  // outcome as the historical per-path rule, including labelled derivatives,
  // leading-zero ids, lookalike names, quarantine names and same-id stems
  // whose recorded identity differs from the selected recording.
  test('grouped precheck resolves the same delete set as the per-path rule',
      () async {
    const id = 123;
    final selected = _writeNamed('123_meeting.opus', 160, 0x11);
    final meetingWav = _writeNamed('123_meeting.wav', 300, 0x12);
    final meetingOgg = _writeNamed('123_meeting.ogg', 64, 0x13);
    final meetingTmp = _writeNamed('123_meeting.ogg.tmp.1', 64, 0x14);
    final meetingPart = _writeNamed('123_meeting.opus.part.2', 64, 0x15);
    final labelledQuarantineLike =
        _writeNamed('123_meeting_x.quarantined-1.opus', 160, 0x16);
    final otherIdentity = _writeNamed('123_other.opus', 160, 0x22);
    final sameIdentityOther = _writeNamed('123_extra.opus', 160, 0x33);
    final recordedWav = _writeNamed('123_old.wav', 120, 0x44);
    final otherStemOgg = _writeNamed('123_old.ogg', 64, 0x45);
    final leadingZero = _writeNamed('00123.opus', 160, 0x55);
    final otherIdLeadingZero = _writeNamed('0023.opus', 160, 0x66);
    final lookalike = _writeNamed('123abc.wav', 44, 0x77);
    final canonicalQuarantineName =
        _writeNamed('123.quarantined-x.opus', 160, 0x88);
    final nextId = _writeNamed('124.opus', 160, 0x99);
    final idStemTemp = _writeNamed('123.ogg.tmp.1', 64, 0xaa);

    final quarantineDir = Directory(p.join(_exports.path, '.quarantine'))
      ..createSync();
    final keptQuarantine = File(p.join(quarantineDir.path, '123_q.opus'))
      ..writeAsBytesSync(List<int>.filled(10, 0xbb), flush: true);
    final cleanupDir = Directory(p.join(_exports.path, '.wav-cleanup'))
      ..createSync();
    final keptCleanup = File(p.join(cleanupDir.path, '123.json'))
      ..writeAsStringSync('{"version":1}', flush: true);

    final provenance = ExportProvenanceIndex(enabled: false);
    _recordExport(
      provenance,
      otherIdentity,
      role: ExportFileRole.opus,
      identity: 7,
      bytes: 160,
    );
    _recordExport(
      provenance,
      recordedWav,
      role: ExportFileRole.wav,
      identity: 9,
      bytes: 120,
      sourceBytes: 120,
    );

    final listing = _filePaths(_exports);
    final candidates = _oracleCandidates(
      path: selected,
      id: id,
      listing: listing,
      provenance: provenance,
    );
    // The fixture must exercise each branch of the rule before comparing.
    expect(
      candidates,
      containsAll(<String>[
        selected,
        meetingWav,
        meetingOgg,
        meetingTmp,
        meetingPart,
        labelledQuarantineLike,
        sameIdentityOther,
        leadingZero,
        idStemTemp,
        p.join(_exports.path, '123.wav'),
      ]),
    );
    for (final untouched in <String>[
      otherIdentity,
      recordedWav,
      otherStemOgg,
      otherIdLeadingZero,
      lookalike,
      canonicalQuarantineName,
      nextId,
    ]) {
      expect(
        candidates,
        isNot(contains(untouched)),
        reason: '${p.basename(untouched)} is not part of the selection',
      );
    }
    final sameIdSupported = <String>{
      for (final path in listing)
        if (ExportCatalog.isSupportedExportPath(path) &&
            ExportCatalog.fileIdFromPath(path) == id)
          path,
    };
    final expectedRemainingFiles = <String>{
      for (final path in listing)
        if (!candidates.contains(path)) path,
    };

    final initialRows = <String>[
      otherIdentity,
      recordedWav,
      selected,
      otherIdLeadingZero,
      nextId,
    ];
    final expectedRows = <String>{
      for (final path in initialRows)
        if (!candidates.contains(path)) path,
      for (final path in sameIdSupported)
        if (!candidates.contains(path) &&
            FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.file)
          path,
    };
    final expectedOrder = ExportCatalog.newestPathsFirst(
      expectedRows,
      rank: (path) => _oracleRank(provenance, path),
    );
    final expectedProjection = <int, String>{};
    for (final path in expectedOrder) {
      final fileId = ExportCatalog.fileIdFromPath(path);
      if (fileId != null) expectedProjection[fileId] = path;
    }

    final controller = _controller(exportProvenance: provenance);
    controller.exportedPaths = List<String>.of(initialRows);
    controller.localPathsByFileId
      ..clear()
      ..[id] = selected
      ..[23] = otherIdLeadingZero
      ..[124] = nextId;

    final result = await controller.deleteLocalExports(<String>[selected]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(selected).existsSync(), isFalse);
    final remainingFiles = _filePaths(_exports).toSet();
    expect(
      remainingFiles,
      expectedRemainingFiles,
      reason: 'the on-disk survivors equal the per-path rule',
    );
    expect(
      remainingFiles,
      containsAll(<String>[
        otherIdentity,
        recordedWav,
        otherStemOgg,
        otherIdLeadingZero,
        lookalike,
        canonicalQuarantineName,
        nextId,
      ]),
    );
    expect(controller.exportedPaths, expectedOrder);
    expect(controller.localPathsByFileId, expectedProjection);
    expect(File(keptQuarantine.path).readAsBytesSync(),
        List<int>.filled(10, 0xbb));
    expect(File(keptCleanup.path).readAsStringSync(), '{"version":1}');
  });

  // LOCK: symbolic links are never followed or removed as a side effect of
  // deleting a sibling, and selecting a link unlinks only the link while the
  // bytes of its target outside the export directory stay untouched.
  test('symlinks are never followed or removed', () async {
    final outside = Directory(p.join(_root.path, 'outside'))..createSync();
    final id = 1792000001;
    final selected = _writeNamed('$id.opus', 160, 0x11);
    final targetBytes = List<int>.filled(160, 0x5a);
    final target = File(p.join(outside.path, 'target-$id.opus'))
      ..writeAsBytesSync(targetBytes, flush: true);
    final linkPath = p.join(_exports.path, '${id}_link.opus');
    Link(linkPath).createSync(target.path);

    final controller = _controller();
    controller.exportedPaths = <String>[selected];
    controller.localPathsByFileId[id] = selected;

    final result = await controller.deleteLocalExports(<String>[selected]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(selected).existsSync(), isFalse);
    expect(FileSystemEntity.typeSync(linkPath, followLinks: false),
        FileSystemEntityType.link);
    expect(File(target.path).existsSync(), isTrue);
    expect(File(target.path).readAsBytesSync(), targetBytes);
    expect(controller.exportedPaths, isEmpty);

    final linkId = 1792000002;
    final linkTargetBytes = List<int>.filled(160, 0x6b);
    final linkTarget = File(p.join(outside.path, 'target-$linkId.opus'))
      ..writeAsBytesSync(linkTargetBytes, flush: true);
    final selectedLinkPath = p.join(_exports.path, '$linkId.opus');
    Link(selectedLinkPath).createSync(linkTarget.path);
    final keepId = 1792000099;
    final keepBytes = List<int>.filled(160, 0x77);
    final keep = _writeNamed('$keepId.opus', 160, 0x77);

    final second = _controller();
    second.exportedPaths = <String>[selectedLinkPath, keep];
    second.localPathsByFileId[linkId] = selectedLinkPath;
    second.localPathsByFileId[keepId] = keep;

    final secondResult =
        await second.deleteLocalExports(<String>[selectedLinkPath]);

    expect(secondResult.deleted, 1);
    expect(secondResult.failed, isEmpty);
    expect(FileSystemEntity.typeSync(selectedLinkPath, followLinks: false),
        FileSystemEntityType.notFound);
    expect(File(linkTarget.path).existsSync(), isTrue);
    expect(File(linkTarget.path).readAsBytesSync(), linkTargetBytes);
    expect(File(keep).existsSync(), isTrue);
    expect(File(keep).readAsBytesSync(), keepBytes);
    expect(second.exportedPaths, <String>[keep]);
    expect(second.localPathsByFileId, <int, String>{keepId: keep});
  });

  // LOCK: a directory whose permissions deny reading or writing refuses the
  // whole batch before any unlink: every file, the catalogue, the storage
  // total, transcript state and provenance records stay exactly as they were.
  test('an unreadable export directory refuses the whole batch', () async {
    final l10n = lookupAppLocalizations(const Locale('zh'));
    final ids = <int>[1793000001, 1793000002, 1793000003];
    final paths = <String>[];
    final bytesByPath = <String, List<int>>{};
    for (var i = 0; i < ids.length; i++) {
      final path = p.join(_exports.path, '${ids[i]}.opus');
      final bytes = List<int>.filled(160, 0x10 + i);
      File(path).writeAsBytesSync(bytes, flush: true);
      paths.add(path);
      bytesByPath[path] = bytes;
    }
    final provenance = ExportProvenanceIndex(enabled: false);
    final tracked = paths.first;
    _recordExport(
      provenance,
      tracked,
      role: ExportFileRole.opus,
      identity: 4,
      bytes: 160,
    );
    final recordBefore = provenance.recordFor(tracked)!;
    final nextIdentityBefore = provenance.nextIdentity;

    final controller = _controller(exportProvenance: provenance);
    controller.exportedPaths = List<String>.of(paths);
    for (var i = 0; i < ids.length; i++) {
      controller.localPathsByFileId[ids[i]] = paths[i];
    }
    const keptText = 'kept transcript';
    const keptSegment = 'kept segment';
    controller.transcriptsByPath[tracked] = keptText;
    controller.transcriptsByFileId[ids.first] = keptText;
    controller.transcriptSegmentsByPath[tracked] = <TranscriptSegment>[
      TranscriptSegment(startMs: 0, endMs: 400, text: keptSegment),
    ];
    controller.speakerAliasesByPath[tracked] = <String, String>{
      '1': 'Speaker A',
    };
    await controller.refreshLocalStorageUsage();
    final bytesBefore = controller.localExportBytes;
    expect(bytesBefore, ids.length * 160);
    expect(controller.localExportCount, ids.length);
    final expectedFailureLines = <String>[
      for (final path in paths)
        l10n.errorFileFailureLine(
          p.basename(path),
          M.localDirInaccessible.text(l10n),
        ),
    ];

    for (final mode in const <String>['600', '300']) {
      Process.runSync('chmod', <String>[mode, _exports.path]);
      addTearDown(() {
        Process.runSync('chmod', <String>['755', _exports.path]);
      });
      late ({int deleted, List<String> failed, String stderr}) outcome;
      try {
        outcome = await _deleteWithStderr(controller, paths);
      } finally {
        Process.runSync('chmod', <String>['755', _exports.path]);
      }
      expect(outcome.deleted, 0, reason: 'mode $mode deletes nothing');
      expect(outcome.failed, expectedFailureLines);
      expect(controller.errorMessage, M.localDirInaccessible.text(l10n));
      if (mode == '600') {
        expect(
          outcome.stderr,
          contains('not writable/searchable (write/search permission)'),
        );
      } else {
        expect(
          outcome.stderr,
          contains('[MicMode] explicit delete refused:'),
        );
      }
      expect(controller.exportedPaths, paths);
      expect(controller.localExportCount, ids.length);
      expect(controller.localExportBytes, bytesBefore);
      expect(controller.transcriptsByPath[tracked], keptText);
      expect(controller.transcriptsByFileId[ids.first], keptText);
      expect(
        controller.transcriptSegmentsByPath[tracked]?.single.text,
        keptSegment,
      );
      expect(
        controller.speakerAliasesByPath[tracked],
        <String, String>{'1': 'Speaker A'},
      );
      final recordAfter = provenance.recordFor(tracked);
      expect(recordAfter?.identity, recordBefore.identity);
      expect(recordAfter?.bytes, recordBefore.bytes);
      expect(recordAfter?.sampleDigest, recordBefore.sampleDigest);
      expect(provenance.nextIdentity, nextIdentityBefore);
      for (var i = 0; i < paths.length; i++) {
        expect(File(paths[i]).existsSync(), isTrue,
            reason: 'mode $mode keeps ${ids[i]}');
        expect(File(paths[i]).readAsBytesSync(), bytesByPath[paths[i]]);
      }
    }
  });

  // RED for a write+search-only directory: the refusal cause must be
  // classified from the failing check (missing, unlistable, non-writable) with
  // the matching stderr line; the baseline reports the 0300 directory as
  // "not writable/searchable" instead of "cannot be listed". The missing and
  // 0600 lines remain byte-identical to the baseline.
  test('precheck refusals distinguish missing, unlistable and non-writable '
      'directories', () async {
    final l10n = lookupAppLocalizations(const Locale('zh'));

    final missingId = 1794000001;
    final missingDir = p.join(_exports.path, 'gone');
    final missingPath = p.join(missingDir, '$missingId.opus');
    final missing = _controller();
    missing.exportedPaths = <String>[missingPath];
    missing.localPathsByFileId[missingId] = missingPath;
    final missingOutcome =
        await _deleteWithStderr(missing, <String>[missingPath]);
    expect(missingOutcome.deleted, 0);
    expect(missingOutcome.failed, <String>[
      l10n.errorFileFailureLine(
        p.basename(missingPath),
        M.fileGoneRefresh.text(l10n),
      ),
    ]);
    expect(missing.errorMessage, M.fileGoneRefresh.text(l10n));
    expect(
      missingOutcome.stderr,
      '[MicMode] explicit delete refused: local export no longer exists '
      '($missingDir/); no file or claim was changed\n',
    );
    expect(Directory(missingDir).existsSync(), isFalse);
    expect(missing.exportedPaths, <String>[missingPath]);

    final lockedId = 1794000002;
    final lockedDir = Directory(p.join(_exports.path, 'locked'))..createSync();
    final lockedPath = p.join(lockedDir.path, '$lockedId.opus');
    final lockedBytes = List<int>.filled(160, 0x31);
    File(lockedPath).writeAsBytesSync(lockedBytes, flush: true);
    Process.runSync('chmod', <String>['300', lockedDir.path]);
    addTearDown(() {
      Process.runSync('chmod', <String>['755', lockedDir.path]);
    });
    final locked = _controller();
    locked.exportedPaths = <String>[lockedPath];
    locked.localPathsByFileId[lockedId] = lockedPath;
    late ({int deleted, List<String> failed, String stderr}) lockedOutcome;
    try {
      lockedOutcome = await _deleteWithStderr(locked, <String>[lockedPath]);
    } finally {
      Process.runSync('chmod', <String>['755', lockedDir.path]);
    }
    expect(lockedOutcome.deleted, 0);
    expect(lockedOutcome.failed, <String>[
      l10n.errorFileFailureLine(
        p.basename(lockedPath),
        M.localDirInaccessible.text(l10n),
      ),
    ]);
    expect(locked.errorMessage, M.localDirInaccessible.text(l10n));
    expect(lockedOutcome.stderr, contains('cannot be listed ('));
    expect(lockedOutcome.stderr, isNot(contains('not writable/searchable')));
    expect(
      lockedOutcome.stderr,
      startsWith(
        '[MicMode] explicit delete refused: local export directory ',
      ),
    );
    expect(
      lockedOutcome.stderr,
      endsWith('); no file or claim was changed\n'),
    );
    expect(File(lockedPath).readAsBytesSync(), lockedBytes);

    final readableId = 1794000003;
    final readableDir = Directory(p.join(_exports.path, 'readable'))
      ..createSync();
    final readablePath = p.join(readableDir.path, '$readableId.opus');
    final readableBytes = List<int>.filled(160, 0x32);
    File(readablePath).writeAsBytesSync(readableBytes, flush: true);
    Process.runSync('chmod', <String>['600', readableDir.path]);
    addTearDown(() {
      Process.runSync('chmod', <String>['755', readableDir.path]);
    });
    final readable = _controller();
    readable.exportedPaths = <String>[readablePath];
    readable.localPathsByFileId[readableId] = readablePath;
    late ({int deleted, List<String> failed, String stderr}) readableOutcome;
    try {
      readableOutcome =
          await _deleteWithStderr(readable, <String>[readablePath]);
    } finally {
      Process.runSync('chmod', <String>['755', readableDir.path]);
    }
    expect(readableOutcome.deleted, 0);
    expect(readableOutcome.failed, <String>[
      l10n.errorFileFailureLine(
        p.basename(readablePath),
        M.localDirInaccessible.text(l10n),
      ),
    ]);
    expect(readable.errorMessage, M.localDirInaccessible.text(l10n));
    expect(
      readableOutcome.stderr,
      '[MicMode] explicit delete refused: local export directory is not '
      'writable/searchable (write/search permission): local export directory '
      'is not writable/searchable (mode=0o40600); no file or claim was '
      'changed\n',
    );
    expect(File(readablePath).readAsBytesSync(), readableBytes);
  });

  // LOCK: when an unlink of an immutable regular `.opus` fails, the selected
  // path keeps its catalogue row, transcript, segments, aliases, duration,
  // metadata, translation, provenance record and device-delete intent; a
  // control delete that succeeds revokes the intent.
  test('a failing unlink keeps the row, transcript, duration and '
      'device-delete intent', () async {
    final l10n = lookupAppLocalizations(const Locale('zh'));
    final id = 1795000001;
    final path = p.join(_exports.path, '$id.opus');
    final originalBytes = List<int>.filled(320, 0x11);
    File(path).writeAsBytesSync(originalBytes, flush: true);
    const keptText = 'kept transcript';
    const keptSegment = 'kept segment';
    const keptTranslation = 'kept translation';
    const keptAlias = 'Speaker A';
    _writeTranscriptsJson(
      TranscriptStore.encode(
        byPath: <String, String>{path: keptText},
        byFileId: <int, String>{id: keptText},
        aliasesByPath: <String, Map<String, String>>{
          path: <String, String>{'1': keptAlias},
        },
        aliasesByFileId: <int, Map<String, String>>{
          id: <String, String>{'1': keptAlias},
        },
        metadata: <String, TranscriptMetadata>{
          'file:$id': const TranscriptMetadata(
            provider: SttProvider.apple,
            sourceLanguage: 'zh-CN',
            revision: 2,
          ),
        },
        translations: <String, RecordingTranslation>{
          'file:$id': const RecordingTranslation(
            text: keptTranslation,
            sourceLanguage: 'zh-CN',
            targetLanguage: 'en-US',
            provider: SttProvider.apple,
            sourceRevision: 2,
          ),
        },
        segmentsByPath: <String, List<TranscriptSegment>>{
          path: <TranscriptSegment>[
            TranscriptSegment(startMs: 0, endMs: 400, text: keptSegment),
          ],
        },
        segmentsByFileId: <int, List<TranscriptSegment>>{
          id: <TranscriptSegment>[
            TranscriptSegment(startMs: 0, endMs: 400, text: keptSegment),
          ],
        },
      ),
    );

    final provenance = ExportProvenanceIndex(enabled: false);
    _recordExport(
      provenance,
      path,
      role: ExportFileRole.opus,
      identity: 5,
      bytes: 320,
    );

    final controller = _controller(load: true, exportProvenance: provenance);
    await controller.transcriptsReady;
    await _until(() => controller.settingsReady, reason: 'settings loaded');
    await _until(
      () => controller.localLibraryLoaded,
      reason: 'local library loaded',
    );
    expect(controller.exportedPaths, <String>[path]);
    expect(controller.localPathsByFileId[id], path);
    expect(controller.transcriptsByPath[path], keptText);
    expect(controller.transcriptsByFileId[id], keptText);
    expect(
      controller.speakerAliasesByPath[path],
      <String, String>{'1': keptAlias},
    );
    expect(
      controller.transcriptSegmentsByPath[path]?.single.text,
      keptSegment,
    );
    controller.localDurationForPath(path);
    await _until(
      () => controller.localDurationForPath(path) != null,
      reason: 'local duration loaded',
    );
    // 320 bytes are two 160-byte, 20 ms Opus frames.
    const expectedDuration = Duration(milliseconds: 40);
    expect(controller.localDurationForPath(path), expectedDuration);

    controller
      ..seedOfflineDeleteClaimForTesting(
        fileId: id,
        opusPath: path,
        manifestBytes: 320,
      )
      ..seedPendingDeviceDeleteForTesting(
        fileId: id,
        opusPath: path,
        bytesReceived: 320,
      );
    controller.setAutoGenerateWav(true);
    await Future<void>.delayed(Duration.zero);
    await AppSettingsStore.debugDrainPendingWrites();
    final settingsBefore = _settingsFile.readAsStringSync();
    expect(_readSettings()['pendingDeviceDeletes'], <int>[id]);

    // The immutable flag makes the precheck see a writable directory while the
    // unlink itself reports "Operation not permitted" (not a missing file).
    Process.runSync('chflags', <String>['uchg', path]);
    addTearDown(() {
      Process.runSync('chflags', <String>['nouchg', path]);
    });
    late ({int deleted, List<String> failed}) result;
    try {
      result = await controller.deleteLocalExports(<String>[path]);
    } finally {
      Process.runSync('chflags', <String>['nouchg', path]);
    }

    final expectedFailure = l10n.errorFileFailureLine(
      p.basename(path),
      l10n.errorDeleteFailedRetry,
    );
    expect(result.deleted, 0);
    expect(result.failed, <String>[expectedFailure]);
    expect(controller.errorMessage, expectedFailure);
    expect(File(path).existsSync(), isTrue);
    expect(File(path).readAsBytesSync(), originalBytes);
    expect(controller.exportedPaths, <String>[path]);
    expect(controller.localPathsByFileId[id], path);
    expect(controller.transcriptsByPath[path], keptText);
    expect(controller.transcriptsByFileId[id], keptText);
    expect(
      controller.speakerAliasesByPath[path],
      <String, String>{'1': keptAlias},
    );
    expect(
      controller.transcriptSegmentsByPath[path]?.single.text,
      keptSegment,
    );
    expect(controller.localDurationForPath(path), expectedDuration);
    final view = controller.recordingView(RecordingReference(fileId: id));
    expect(view.path, path);
    expect(view.text, keptText);
    expect(view.sourceLanguage, 'zh-CN');
    expect(view.translation?.text, keptTranslation);
    expect(view.segments?.single.text, keptSegment);
    expect(controller.offlineDeleteClaimCount, 1);
    expect(controller.pendingDeviceDeleteCount, 1);
    expect(controller.pendingDeviceDeleteIds, <int>[id]);
    final status = controller.deviceDeleteStatusForFileId(id);
    expect(
      status == null ||
          status.stage != DeviceDeleteStage.kept ||
          status.reason != DeviceDeleteReason.localIncomplete,
      isTrue,
      reason: 'a failed unlink must not record the local-copy-kept decision',
    );
    expect(provenance.recordFor(path)?.identity, 5);
    expect(_settingsFile.readAsStringSync(), settingsBefore);
    expect(_readSettings()['pendingDeviceDeletes'], <int>[id]);
    expect(_ble.writes, isEmpty);

    // Control: the same deletion on a writable file succeeds and revokes the
    // device-delete intent.
    controller.dispose();
    await _drainStores();
    if (_settingsFile.existsSync()) _settingsFile.deleteSync();
    if (_transcriptsFile.existsSync()) _transcriptsFile.deleteSync();
    final controlId = id + 1;
    final controlPath = p.join(_exports.path, '$controlId.opus');
    File(controlPath).writeAsBytesSync(List<int>.filled(320, 0x22), flush: true);
    final control = _controller();
    control.exportedPaths = <String>[controlPath];
    control.localPathsByFileId[controlId] = controlPath;
    control.transcriptsByPath[controlPath] = 'control transcript';
    control
      ..seedOfflineDeleteClaimForTesting(
        fileId: controlId,
        opusPath: controlPath,
        manifestBytes: 320,
      )
      ..seedPendingDeviceDeleteForTesting(
        fileId: controlId,
        opusPath: controlPath,
        bytesReceived: 320,
      );
    control.setAutoGenerateWav(true);
    await Future<void>.delayed(Duration.zero);
    await AppSettingsStore.debugDrainPendingWrites();
    expect(_readSettings()['pendingDeviceDeletes'], <int>[controlId]);

    final controlResult =
        await control.deleteLocalExports(<String>[controlPath]);

    expect(controlResult.deleted, 1);
    expect(controlResult.failed, isEmpty);
    expect(File(controlPath).existsSync(), isFalse);
    expect(control.exportedPaths, isEmpty);
    expect(control.localPathsByFileId, isEmpty);
    expect(control.transcriptsByPath.containsKey(controlPath), isFalse);
    expect(control.offlineDeleteClaimCount, 0);
    expect(control.pendingDeviceDeleteCount, 0);
    expect(control.pendingDeviceDeleteIds, isEmpty);
    expect(
      control.deviceDeleteStatusForFileId(controlId),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.localIncomplete,
        localCopyConfirmed: false,
      ),
    );
    expect(_readSettings()['pendingDeviceDeletes'], isNull);
    expect(File(path).existsSync(), isTrue);
  });

  // LOCK: the non-recursive precheck and unlink never descend into the
  // first-level `.quarantine/` or `.wav-cleanup/` directories: their files
  // keep their bytes and never enter the catalogue, even when their names
  // look like the selected export or a supported export path.
  test('quarantine and wav cleanup directories are never reached', () async {
    const id = 700;
    final selected = File(p.join(_exports.path, '$id.opus'))
      ..writeAsBytesSync(List<int>.filled(160, 0x11), flush: true);
    final quarantineDir = Directory(p.join(_exports.path, '.quarantine'))
      ..createSync();
    final qSameName = File(p.join(quarantineDir.path, '$id.opus'))
      ..writeAsBytesSync(List<int>.filled(20, 0x22), flush: true);
    final qSupported = File(p.join(quarantineDir.path, '${id}_old.opus'))
      ..writeAsBytesSync(List<int>.filled(30, 0x33), flush: true);
    final cleanupDir = Directory(p.join(_exports.path, '.wav-cleanup'))
      ..createSync();
    final markerOther = File(p.join(cleanupDir.path, '${id + 1}.json'))
      ..writeAsStringSync('{"version":1,"fileId":${id + 1}}', flush: true);
    final cleanupSupported =
        File(p.join(cleanupDir.path, '${id}_deleted.wav'))
          ..writeAsBytesSync(List<int>.filled(40, 0x44), flush: true);
    final protected = <File>[
      qSameName,
      qSupported,
      markerOther,
      cleanupSupported,
    ];
    final bytesBefore = <String, List<int>>{
      for (final file in protected) file.path: file.readAsBytesSync(),
    };

    final controller = _controller();
    controller.exportedPaths = <String>[selected.path];
    controller.localPathsByFileId[id] = selected.path;

    final result = await controller.deleteLocalExports(<String>[selected.path]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(selected.existsSync(), isFalse);
    expect(quarantineDir.existsSync(), isTrue);
    expect(cleanupDir.existsSync(), isTrue);
    for (final file in protected) {
      expect(File(file.path).existsSync(), isTrue,
          reason: '${p.basename(file.path)} must survive');
      expect(File(file.path).readAsBytesSync(), bytesBefore[file.path]);
    }
    expect(controller.exportedPaths, isEmpty);
    expect(
      controller.exportedPaths.where(
        (path) =>
            p.isWithin(quarantineDir.path, path) ||
            p.isWithin(cleanupDir.path, path),
      ),
      isEmpty,
    );
    expect(controller.localPathsByFileId, isEmpty);
  });
}

// ── harness ────────────────────────────────────────────────────────────────

RecorderController _controller({
  bool load = false,
  ExportProvenanceIndex? exportProvenance,
}) {
  final controller = RecorderController(
    loadPersistedState: load,
    ble: _ble,
    exportProvenance: exportProvenance,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: load
        ? () async => (bound: false, device: null, info: null)
        : null,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  controller.autoRealtime = false;
  if (!load) {
    controller
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
  }
  addTearDown(controller.dispose);
  return controller;
}

Future<({int deleted, List<String> failed, String stderr})> _deleteWithStderr(
  RecorderController controller,
  Iterable<String> paths,
) async {
  final fake = _FakeStdout();
  final result = await IOOverrides.runZoned(
    () => controller.deleteLocalExports(paths),
    stderr: () => fake,
  );
  return (
    deleted: result.deleted,
    failed: result.failed,
    stderr: fake.buffer.toString(),
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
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

Future<void> _drainStores() async {
  for (final pending in <Future<void>>[
    AppSettingsStore.debugDrainPendingWrites(),
    TranscriptStore.debugDrainPendingWrites(),
    ExportProvenanceIndex.debugDrainPendingWrites(),
  ]) {
    try {
      await pending.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}

void _restorePermissions() {
  if (!_root.existsSync()) return;
  try {
    Process.runSync('chmod', <String>['-R', 'u+rwx', _root.path]);
  } catch (_) {}
  try {
    Process.runSync('chflags', <String>['-R', 'nouchg', _root.path]);
  } catch (_) {}
}

File get _settingsFile => File(AppSettingsStore.debugFileOverride!.path);

File get _transcriptsFile =>
    File(p.join(_root.path, AppPaths.appDirName, 'transcripts.json'));

void _writeTranscriptsJson(Map<String, dynamic> data) {
  _transcriptsFile.parent.createSync(recursive: true);
  _transcriptsFile.writeAsStringSync(jsonEncode(data), flush: true);
}

Map<String, dynamic> _readSettings() {
  final file = _settingsFile;
  if (!file.existsSync()) return <String, dynamic>{};
  final decoded = jsonDecode(file.readAsStringSync());
  return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
}

String _writeNamed(String name, int bytes, int fill) {
  final path = p.join(_exports.path, name);
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill), flush: true);
  return path;
}

List<String> _filePaths(Directory dir) => dir
    .listSync(followLinks: false)
    .whereType<File>()
    .map((file) => file.path)
    .toList();

void _recordExport(
  ExportProvenanceIndex index,
  String path, {
  required ExportFileRole role,
  required int identity,
  required int bytes,
  int? sourceBytes,
}) {
  final fingerprint = LocalFileFingerprint.capture(
    path,
    expectedLength: bytes,
  );
  expect(fingerprint, isNotNull, reason: 'fingerprint for $path');
  index.recordVerified(
    path: path,
    role: role,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: sourceBytes ?? bytes,
    deviceId: 'recorder-A',
    bytes: bytes,
    modifiedUs: fingerprint!.modifiedUs,
    changedUs: fingerprint.changedUs,
    sampleDigest: fingerprint.sampleDigest,
  );
}

// ── per-path rule oracle ───────────────────────────────────────────────────

const List<String> _ownedSuffixes = <String>[
  '.opus.incomplete',
  '.wav.part',
  '.opus.part',
  '.opus.bin.ogg',
  '.ogg',
  '.wav',
  '.opus.bin',
  '.opus',
];
final RegExp _oggTempSuffix = RegExp(r'\.ogg\.tmp(?:\.\d+)?$');
final RegExp _opusPartSuffix = RegExp(r'\.opus\.part\.\d+$');
final RegExp _wavPartSuffix = RegExp(r'\.wav\.part\.\d+$');

String? _oracleStemForName(String name, int id) {
  if (!LocalExportDerivatives.isOwnedName(name, id)) return null;
  for (final suffix in _ownedSuffixes) {
    if (name.endsWith(suffix)) {
      return name.substring(0, name.length - suffix.length);
    }
  }
  final temp =
      _oggTempSuffix.firstMatch(name) ??
      _opusPartSuffix.firstMatch(name) ??
      _wavPartSuffix.firstMatch(name);
  if (temp == null) return null;
  return name.substring(0, temp.start);
}

int _oracleIdentityOf(ExportProvenanceIndex provenance, String path) =>
    provenance.recordFor(path)?.identity ?? 0;

int _oracleStemIdentity(
  ExportProvenanceIndex provenance,
  String dir,
  String stem,
) {
  final base = p.join(dir, stem);
  final opus = provenance.recordFor('$base.opus');
  if (opus != null) return opus.identity;
  final wav = provenance.recordFor('$base.wav');
  if (wav != null) return wav.identity;
  return 0;
}

Set<String> _oracleCandidates({
  required String path,
  required int? id,
  required List<String> listing,
  required ExportProvenanceIndex provenance,
}) {
  final dir = p.dirname(path);
  final candidates = <String>{path};
  if (id == null) return candidates;
  final selectedStem = _oracleStemForName(p.basename(path), id);
  final selectedIdentity = _oracleIdentityOf(provenance, path);
  bool belongs(String candidate) {
    if (candidate == path) return true;
    final stem = _oracleStemForName(p.basename(candidate), id);
    if (stem == null || stem == selectedStem) return true;
    return selectedIdentity == _oracleStemIdentity(provenance, dir, stem);
  }

  for (final entityPath in listing) {
    if (!LocalExportDerivatives.isOwnedName(p.basename(entityPath), id)) {
      continue;
    }
    if (belongs(entityPath)) candidates.add(entityPath);
  }
  for (final name in LocalExportDerivatives.explicitDeleteNames(
    p.basename(path),
    id,
  )) {
    final candidate = p.join(dir, name);
    if (belongs(candidate)) candidates.add(candidate);
  }
  return candidates;
}

int _oracleRank(ExportProvenanceIndex provenance, String path) {
  final record = provenance.recordFor(path);
  if (record == null) return 0;
  if (record.role == ExportFileRole.wav && record.identity >= 1) {
    final current = provenance.recordsForFileId(record.fileId).any(
      (other) =>
          other.role == ExportFileRole.opus &&
          other.identity == record.identity &&
          other.sourceVersion == record.sourceVersion &&
          other.sourceBytes == record.sourceBytes,
    );
    if (!current) return 0;
  }
  return record.identity;
}

// ── fakes ──────────────────────────────────────────────────────────────────

/// Minimal `BleService` stand-in: no platform channel, no device.
class _FakeBle extends BleService {
  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<DecodedPacket> get packets => const Stream<DecodedPacket>.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults =>
      const Stream<List<ScannedDevice>>.empty();

  @override
  Stream<bool> get connectionState => const Stream<bool>.empty();

  @override
  Stream<String> get logs => const Stream<String>.empty();

  @override
  Stream<bool> get adapterOn => const Stream<bool>.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.of(frame));
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {}
}

/// Captures `stderr` writes made inside an `IOOverrides.runZoned` scope.
final class _FakeStdout implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) {
    buffer.write(object ?? 'null');
  }

  @override
  void writeln([Object? object = '']) {
    buffer.writeln(object ?? '');
  }

  @override
  void add(List<int> data) {
    buffer.write(utf8.decode(data, allowMalformed: true));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('unexpected Stdout call: ${invocation.memberName}');
}
