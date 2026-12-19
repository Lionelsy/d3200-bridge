// Explicit local-export lifecycle: deleting one recording removes every
// first-level artifact the app may have written for that id, renaming moves
// the row without leaving the old stem's OGG cache behind, and an exports
// directory that cannot be listed — or can be listed but not searched/written
// (modes 0600/0400/0640) — refuses the whole batch before anything is
// unlinked, revoking no claim and keeping the catalogue intact. A missing
// parent directory is reported as a stale row instead.
//
// These tests drive the real RecorderController against an isolated app root
// (`installAppTestRoot`); no BLE link, bridge or playback is involved.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

/// Runs [body] with [dir] at write+execute but without read permission, so
/// `Directory.list` fails while deleting a known basename would still work.
///
/// `chmod 700` runs in `finally` before the value is returned or the failure
/// rethrown, so a failing assertion can never leave the test root unreadable
/// for the next test or for [removeAppTestRoot].
Future<T> withUnreadableDirectory<T>(
  Directory dir,
  Future<T> Function() body,
) async {
  Process.runSync('chmod', ['300', dir.path]);
  try {
    // Premise: readdir really fails while unlink still works.
    await expectLater(dir.list().toList(), throwsA(isA<FileSystemException>()));
    return await body();
  } finally {
    Process.runSync('chmod', ['700', dir.path]);
  }
}

/// Deletes [path] while its exports directory cannot be listed. The complete
/// same-id set is unknown in that state, so the controller must refuse.
Future<({int deleted, List<String> failed})> deleteWithUnreadableExports(
  Directory exportsDir,
  RecorderController controller,
  String path,
) => withUnreadableDirectory(
  exportsDir,
  () => controller.deleteLocalExports([path]),
);

/// Runs [body] with [dir] at [mode] (0600/0400/0640): `readdir` still returns
/// the entry names, but without search/write permission every stat, create and
/// unlink inside the directory fails with EACCES. This is the state that used
/// to look like a successful delete because `File.exists()` answers false for
/// present files.
///
/// `chmod 700` runs in `finally`, before the value is returned or a failure
/// rethrown, so the test root never stays restricted.
Future<T> withReadableButUnsearchableDirectory<T>(
  Directory dir,
  String mode,
  Future<T> Function() body,
) async {
  Process.runSync('chmod', [mode, dir.path]);
  try {
    // Premise: readdir works (names are visible) while search access is gone.
    final names = dir
        .listSync(followLinks: false)
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(names, isNotEmpty);
    expect(
      File(p.join(dir.path, names.first)).existsSync(),
      isFalse,
      reason: 'mode $mode must remove search access (stat fails -> false)',
    );
    return await body();
  } finally {
    Process.runSync('chmod', ['700', dir.path]);
  }
}

/// Runs [body] with [dir] at mode 0500: entry names and stats work, but
/// creating or removing anything inside is denied. This is the "readable but
/// not writable" state the old per-file partial-failure case used; a delete
/// batch must now refuse as a whole instead of unlinking the writable rows.
///
/// `chmod 700` runs in `finally`, before the value is returned or a failure
/// rethrown.
Future<T> withUnwritableDirectory<T>(
  Directory dir,
  Future<T> Function() body,
) async {
  Process.runSync('chmod', ['500', dir.path]);
  try {
    final names = dir
        .listSync(followLinks: false)
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(names, isNotEmpty);
    // Premise: search still works, so `File.exists()` tells the truth ...
    expect(File(p.join(dir.path, names.first)).existsSync(), isTrue);
    // ... while a new entry cannot be created.
    await expectLater(
      File(p.join(dir.path, '.write-probe')).writeAsBytes(const [1]),
      throwsA(isA<FileSystemException>()),
    );
    return await body();
  } finally {
    Process.runSync('chmod', ['700', dir.path]);
  }
}

/// Asserts the create/remove pre-check left no `.delete-probe*` entry.
///
/// Call only while [dir] is readable; `withUnreadableDirectory` restores 0700
/// before returning, so 0300 tests check after the helper has returned.
void expectNoDeleteProbeLeftovers(Directory dir) {
  final leftovers = dir
      .listSync(followLinks: false)
      .map((entity) => p.basename(entity.path))
      .where((name) => name.startsWith('.delete-probe'))
      .toList();
  expect(leftovers, isEmpty, reason: '${dir.path} keeps $leftovers');
}

/// Seeds the claim + queued device delete pair an offline finalize leaves.
void seedClaimAndPendingDeviceDelete(
  RecorderController controller, {
  required int fileId,
  required String opusPath,
}) {
  controller
    ..seedOfflineDeleteClaimForTesting(
      fileId: fileId,
      opusPath: opusPath,
      manifestBytes: File(opusPath).lengthSync(),
    )
    ..seedPendingDeviceDeleteForTesting(fileId: fileId, opusPath: opusPath);
}

/// Root and Windows cannot reproduce directory permission denials.
bool skipUnlessDirectoryPermissionsEnforced() {
  if (Platform.isWindows) {
    markTestSkipped('needs Unix directory permissions');
    return true;
  }
  final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
  if (uid == '0') {
    markTestSkipped('root bypasses directory permissions');
    return true;
  }
  return false;
}

/// The refusal must be user-facing and say nothing was deleted. Assertions
/// stay on these substrings instead of pinning the full private wording.
void expectExportDirAccessRefusal(String? message) {
  expect(message, isNotNull);
  expect(message, contains('目录'));
  expect(message, contains('权限'));
  expect(message, contains('未删除'));
}

/// macOS ACLs (`chmod +a`) and `chflags` do not exist elsewhere, and root
/// bypasses both.
bool skipUnlessMacAclAndFileFlags() {
  if (!Platform.isMacOS) {
    markTestSkipped('needs macOS ACLs and chflags');
    return true;
  }
  return skipUnlessDirectoryPermissionsEnforced();
}

/// Applies one ACL [entry] to [dir], proves `ls -le` lists it, runs [body],
/// then removes exactly that entry and restores mode 0700 in `finally`.
///
/// The ACL is directory metadata: `ls` still works, so the premise is checked
/// without creating a scratch file that a denying ACL might refuse to let us
/// remove again.
Future<T> withDirectoryAcl<T>(
  Directory dir,
  String entry,
  Future<T> Function() body,
) async {
  try {
    final added = Process.runSync('chmod', ['+a', entry, dir.path]);
    expect(added.exitCode, 0, reason: added.stderr.toString());
    final listed = Process.runSync('ls', ['-led', dir.path]).stdout.toString();
    expect(listed, contains(entry.split(' ').last), reason: listed);
    return await body();
  } finally {
    Process.runSync('chmod', ['-a', entry, dir.path]);
    Process.runSync('chmod', ['700', dir.path]);
  }
}

/// Marks [files] immutable (`chflags uchg`), runs [body], and restores
/// `nouchg` on every file it managed to flag in `finally`.
Future<T> withImmutableFiles<T>(
  Iterable<File> files,
  Future<T> Function() body,
) async {
  final flagged = <File>[];
  try {
    for (final file in files) {
      final result = Process.runSync('chflags', ['uchg', file.path]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      flagged.add(file);
    }
    return await body();
  } finally {
    for (final file in flagged) {
      Process.runSync('chflags', ['nouchg', file.path]);
    }
  }
}

/// Seeds both STT projections production keeps for one local export.
void seedTranscriptFor(
  RecorderController controller, {
  required int fileId,
  required Iterable<String> paths,
}) {
  for (final path in paths) {
    controller.transcriptsByPath[path] = 'text:$fileId:${p.basename(path)}';
  }
  controller.transcriptsByFileId[fileId] = 'text:$fileId';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;
  late Directory exports;

  setUpAll(() async {
    root = await installAppTestRoot('local_export_lifecycle_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(root);
  });

  setUp(() async {
    exports = root.exportsDir;
    if (await exports.exists()) {
      await exports.delete(recursive: true);
    }
    await exports.create(recursive: true);
  });

  tearDown(() {
    // Backstop only: helpers restore their ACL/flag in `finally`. A failed
    // assertion must never leave exports unreadable or immutable for the next
    // test's recursive setUp delete or for the root cleanup.
    if (!Platform.isMacOS || !exports.existsSync()) return;
    try {
      Process.runSync('chmod', ['-N', exports.path]);
      Process.runSync('chmod', ['700', exports.path]);
      Process.runSync('chflags', ['-R', 'nouchg', exports.path]);
    } catch (_) {}
  });

  File write(String name, {int bytes = 1}) =>
      File(p.join(exports.path, name))
        ..writeAsBytesSync(List<int>.filled(bytes, 0x5a));

  /// Builds a controller whose catalogue already lists [paths] and whose
  /// `{fileId: path}` index is the projection production keeps.
  RecorderController controllerFor(Iterable<String> paths) {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    controller.exportedPaths = paths.toList();
    for (final path in paths) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id != null) controller.localPathsByFileId[id] = path;
    }
    return controller;
  }

  test('explicit delete removes every artifact written for one id', () async {
    const id = 1800000001;
    final stem = p.join(exports.path, '$id');
    final artifacts = <String>[
      '$stem.opus',
      '$stem.wav',
      '$stem.ogg',
      '$stem.opus.bin',
      '$stem.opus.bin.ogg',
      '$stem.opus.incomplete',
      '$stem.opus.part',
      '$stem.wav.part',
      '$stem.ogg.tmp',
      '$stem.ogg.tmp.3',
      '${stem}_Take 1.ogg',
      '${stem}_Take 1.wav',
    ];
    for (final path in artifacts) {
      write(p.basename(path));
    }
    final markerDirectory = Directory(p.join(exports.path, '.wav-cleanup'));
    await markerDirectory.create();
    final marker = File(p.join(markerDirectory.path, '$id.json'))
      ..writeAsStringSync('{}');
    final markerTmp = File('${marker.path}.tmp')..writeAsStringSync('{}');

    final controller = controllerFor([artifacts.first]);

    final result = await controller.deleteLocalExports([artifacts.first]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(controller.statusMessage, '已删除 1 个本地录音');
    expect(controller.errorMessage, isNull);
    for (final path in artifacts) {
      expect(File(path).existsSync(), isFalse, reason: path);
    }
    expect(marker.existsSync(), isFalse);
    expect(markerTmp.existsSync(), isFalse);
    expect(controller.exportedPaths, isEmpty);
    expect(controller.localPathsByFileId, isEmpty);
  });

  test('other ids, .quarantine and quarantined names are untouched', () async {
    const id = 1800000011;
    const otherId = 1800000012;
    final selected = write('$id.opus');
    final selectedWav = write('$id.wav');
    final selectedOgg = write('$id.ogg');
    final otherOpus = write('$otherId.opus');
    final otherWav = write('$otherId.wav');
    final otherOgg = write('${otherId}_Take 1.ogg');
    // A first-level quarantine-shaped file is not deleted even though its
    // leading digits name the selected id; the real quarantine directory is
    // checked separately below.
    final quarantinedName = write('$id.quarantined-1.opus');
    final quarantine = Directory(p.join(exports.path, '.quarantine'));
    await quarantine.create();
    final quarantinedOld = File(p.join(quarantine.path, '$id.opus'))
      ..writeAsBytesSync([1]);
    final quarantinedOther = File(
      p.join(quarantine.path, '$otherId.quarantined-2.ogg'),
    )..writeAsBytesSync([2]);
    final markers = Directory(p.join(exports.path, '.wav-cleanup'));
    await markers.create();
    final otherMarker = File(p.join(markers.path, '$otherId.json'))
      ..writeAsStringSync('{}');

    final controller = controllerFor([selected.path, otherOpus.path]);

    final result = await controller.deleteLocalExports([selected.path]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    for (final path in [selected.path, selectedWav.path, selectedOgg.path]) {
      expect(File(path).existsSync(), isFalse, reason: path);
    }
    for (final path in [
      otherOpus.path,
      otherWav.path,
      otherOgg.path,
      quarantinedName.path,
      quarantinedOld.path,
      quarantinedOther.path,
      otherMarker.path,
    ]) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
    expect(controller.exportedPaths, [otherOpus.path]);
    expect(controller.localPathsByFileId[otherId], otherOpus.path);
    expect(controller.localPathsByFileId.containsKey(id), isFalse);
  });

  test('deleting a label containing .quarantined- removes its OGG cache', () async {
    const id = 1800000051;
    final source = write('$id.opus');
    final controller = controllerFor([source.path]);

    // The user label itself may contain `.quarantined-`; the renamed export is
    // still an ordinary local recording of this id, not a quarantine artifact.
    final renamed = await controller.renameLocalExport(
      source.path,
      'x.quarantined-1',
    );
    final renamedPath = p.join(exports.path, '${id}_x.quarantined-1.opus');
    expect(renamed, renamedPath);
    expect(controller.exportedPaths, [renamedPath]);
    final ogg = write('${id}_x.quarantined-1.ogg');
    // A real first-level `<id>.quarantined-…` name stays excluded, and the
    // nested quarantine directory is never part of a first-level delete.
    final quarantineShaped = write('$id.quarantined-9.opus');
    final quarantine = Directory(p.join(exports.path, '.quarantine'));
    await quarantine.create();
    final quarantinedCopy = File(
      p.join(quarantine.path, '${id}_x.quarantined-1.opus'),
    )..writeAsBytesSync([0x51]);

    final result = await controller.deleteLocalExports([renamedPath]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(File(renamedPath).existsSync(), isFalse);
    expect(ogg.existsSync(), isFalse);
    expect(quarantineShaped.existsSync(), isTrue);
    expect(quarantinedCopy.existsSync(), isTrue);
    expect(controller.exportedPaths, isEmpty);
    expect(controller.localPathsByFileId.containsKey(id), isFalse);
  });

  test(
    'deleting the WAV row removes the same stem Opus export and OGG',
    () async {
      const id = 1800000052;
      final opus = write('${id}_Take 1.opus');
      final wav = write('${id}_Take 1.wav');
      final ogg = write('${id}_Take 1.ogg');
      final controller = controllerFor([wav.path]);

      final result = await controller.deleteLocalExports([wav.path]);

      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      for (final file in [wav, opus, ogg]) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
      expect(controller.exportedPaths, isEmpty);
      expect(controller.localPathsByFileId.containsKey(id), isFalse);
    },
  );

  test('the real .quarantine directory survives delete and rename', () async {
    const id = 1800000053;
    final old = write('${id}_Old.opus');
    final quarantine = Directory(p.join(exports.path, '.quarantine'));
    await quarantine.create();
    final quarantinedOpus = File(p.join(quarantine.path, '${id}_Old.opus'))
      ..writeAsBytesSync([0x21]);
    final quarantinedOgg = File(p.join(quarantine.path, '${id}_Old.ogg'))
      ..writeAsBytesSync([0x22]);
    final controller = controllerFor([old.path]);

    final renamed = await controller.renameLocalExport(old.path, 'New');
    expect(File(renamed).existsSync(), isTrue);
    expect(quarantinedOpus.existsSync(), isTrue);
    expect(quarantinedOgg.existsSync(), isTrue);

    final result = await controller.deleteLocalExports([renamed]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(quarantinedOpus.existsSync(), isTrue);
    expect(quarantinedOgg.existsSync(), isTrue);
  });

  group('when the exports directory cannot be listed', () {
    // `chmod 300` keeps unlink/traverse (write+execute) but removes readdir.
    // The controller cannot know the id's complete sibling set, so it must
    // refuse the whole batch instead of deleting a fallback subset.
    // Root and Windows cannot reproduce that combination.
    test(
      'explicit delete refuses the whole id and keeps every artifact',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        const id = 1800000061;
        final selected = write('${id}_x.quarantined-1.opus', bytes: 3);
        final ogg = write('${id}_x.quarantined-1.ogg', bytes: 4);
        final wav = write('${id}_x.quarantined-1.wav', bytes: 5);
        final incomplete = write(
          '${id}_x.quarantined-1.opus.incomplete',
          bytes: 6,
        );
        // A canonical same-id name the old deterministic fallback used to add.
        final canonicalPart = write('$id.opus.part', bytes: 7);
        final controller = controllerFor([selected.path]);
        // Both a still-pending offline claim and a queued device delete point
        // at the same local copy. The refused delete must leave them intact;
        // revoking them would silently keep the device file for a delete that
        // never happened.
        controller
          ..seedOfflineDeleteClaimForTesting(
            fileId: id,
            opusPath: selected.path,
            manifestBytes: selected.lengthSync(),
          )
          ..seedPendingDeviceDeleteForTesting(
            fileId: id,
            opusPath: selected.path,
          );
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await deleteWithUnreadableExports(
          exports,
          controller,
          selected.path,
        );

        expect(result.deleted, 0);
        expect(result.failed, hasLength(1));
        expect(result.failed.single, contains(p.basename(selected.path)));
        expectExportDirAccessRefusal(result.failed.single);
        expectExportDirAccessRefusal(controller.errorMessage);
        for (final file in [selected, ogg, wav, incomplete, canonicalPart]) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
        expect(selected.lengthSync(), 3);
        expect(ogg.lengthSync(), 4);
        expect(wav.lengthSync(), 5);
        expect(incomplete.lengthSync(), 6);
        expect(canonicalPart.lengthSync(), 7);
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        // The pre-check runs before the device-delete lock, so no claim or
        // queued delete was revoked and no "kept" decision was recorded.
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [id]);
        expect(controller.deviceDeleteStatusForFileId(id), isNull);
        // The helper's finally restored 0700, so teardown can clean the root
        // and the write/search probe left no scratch entry behind.
        expect(exports.listSync(), isNotEmpty);
        expectNoDeleteProbeLeftovers(exports);
      },
    );

    test(
      'an oversized path-only row is refused while exports is unreadable and '
      'deletable after 0700 is restored',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        // A digit run that overflows `int` is still a supported export name,
        // but `fileIdFromPath` returns null, so no same-id set exists.
        const pathOnlyName = '99999999999999999999.opus';
        expect(ExportCatalog.isSupportedExportPath(pathOnlyName), isTrue);
        final selected = write(pathOnlyName, bytes: 3);
        expect(ExportCatalog.fileIdFromPath(selected.path), isNull);
        // Without an id the same-prefix sibling cannot be matched; it must
        // survive both the refused attempt and the path-only delete.
        final sibling = write('99999999999999999999.wav', bytes: 4);
        final controller = controllerFor([selected.path, sibling.path]);
        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await deleteWithUnreadableExports(
          exports,
          controller,
          selected.path,
        );

        expect(result.deleted, 0);
        expect(result.failed, hasLength(1));
        expect(result.failed.single, contains(p.basename(selected.path)));
        expectExportDirAccessRefusal(result.failed.single);
        expectExportDirAccessRefusal(controller.errorMessage);
        expect(selected.existsSync(), isTrue);
        expect(selected.lengthSync(), 3);
        expect(sibling.existsSync(), isTrue);
        expect(sibling.lengthSync(), 4);
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        expect(exports.listSync(), isNotEmpty);
        expectNoDeleteProbeLeftovers(exports);

        // The helper restored 0700, so the path-only row itself can now be
        // deleted; the sibling is not part of an id-less selection.
        final retried = await controller.deleteLocalExports([selected.path]);

        expect(retried.deleted, 1);
        expect(retried.failed, isEmpty);
        expect(controller.errorMessage, isNull);
        expect(selected.existsSync(), isFalse);
        expect(sibling.existsSync(), isTrue);
        expect(controller.exportedPaths, [sibling.path]);
        expect(controller.localPathsByFileId, isEmpty);
      },
    );

    test('rename removes the old OGG cache before listing', () async {
      if (skipUnlessDirectoryPermissionsEnforced()) return;
      const id = 1800000062;
      final old = write('${id}_Old.opus');
      final oldOgg = write('${id}_Old.ogg');
      final oldOggTmp = write('${id}_Old.ogg.tmp');
      final controller = controllerFor([old.path]);

      Process.runSync('chmod', ['300', exports.path]);
      late final ({String? newPath, String? failure}) result;
      try {
        await expectLater(
          Directory(exports.path).list().toList(),
          throwsA(isA<FileSystemException>()),
        );
        result = await controller.renameLocalExportCore(old.path, 'New');
      } finally {
        Process.runSync('chmod', ['700', exports.path]);
      }

      final newPath = p.join(exports.path, '${id}_New.opus');
      expect(result.failure, isNull);
      expect(result.newPath, newPath);
      expect(File(newPath).existsSync(), isTrue);
      expect(old.existsSync(), isFalse);
      expect(oldOgg.existsSync(), isFalse);
      expect(oldOggTmp.existsSync(), isFalse);
      expectNoDeleteProbeLeftovers(exports);
      expect(controller.exportedPaths, [newPath]);
      expect(controller.localPathsByFileId[id], newPath);
    });

    test('a refused two-stem delete leaves the catalogue intact, then succeeds '
        'after the permission is restored', () async {
      if (skipUnlessDirectoryPermissionsEnforced()) return;
      const id = 1800000091;
      const otherId = 1800000092;
      final aOpus = write('${id}_A.opus', bytes: 3);
      final aOgg = write('${id}_A.ogg', bytes: 4);
      // The catalogue keeps one row per id and prefers the WAV, so `_B.wav`
      // is the visible row while the `_A` stem still exists on disk.
      final bWav = write('${id}_B.wav', bytes: 5);
      final otherOpus = write('$otherId.opus', bytes: 6);

      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      await controller.refreshLocalFiles();
      expect(controller.exportedPaths, contains(bWav.path));
      expect(controller.localPathsByFileId[id], bWav.path);
      final beforePaths = List<String>.from(controller.exportedPaths);
      final beforeIndex = Map<int, String>.from(controller.localPathsByFileId);

      final refused = await deleteWithUnreadableExports(
        exports,
        controller,
        bWav.path,
      );

      // Unreadable exports: the id's complete derivative set is unknown, so
      // the delete is refused before any claim is revoked or file unlinked.
      expect(refused.deleted, 0);
      expect(refused.failed, hasLength(1));
      expect(refused.failed.single, contains(p.basename(bWav.path)));
      expectExportDirAccessRefusal(refused.failed.single);
      expectExportDirAccessRefusal(controller.errorMessage);
      for (final file in [aOpus, aOgg, bWav, otherOpus]) {
        expect(file.existsSync(), isTrue, reason: file.path);
      }
      expect(aOpus.lengthSync(), 3);
      expect(aOgg.lengthSync(), 4);
      expect(bWav.lengthSync(), 5);
      expect(otherOpus.lengthSync(), 6);
      expect(controller.exportedPaths, beforePaths);
      expect(Map<int, String>.from(controller.localPathsByFileId), beforeIndex);
      expect(controller.localPathsByFileId[id], bWav.path);
      expect(exports.listSync(), isNotEmpty);

      // With 0700 restored the same selected row now deletes the whole id.
      final deleted = await controller.deleteLocalExports([bWav.path]);

      expect(deleted.deleted, 1);
      expect(deleted.failed, isEmpty);
      expect(controller.errorMessage, isNull);
      expect(controller.statusMessage, '已删除 1 个本地录音');
      for (final file in [aOpus, aOgg, bWav]) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
      expect(otherOpus.existsSync(), isTrue);
      expect(controller.exportedPaths, [otherOpus.path]);
      expect(controller.localPathsByFileId.containsKey(id), isFalse);
      expect(controller.localPathsByFileId[otherId], otherOpus.path);

      // A surviving labelled stem would make the deleted id reappear here.
      await controller.refreshLocalFiles();
      expect(controller.localLibraryLoadFailed, isFalse);
      expect(controller.localPathsByFileId.containsKey(id), isFalse);
      expect(
        controller.exportedPaths.where(
          (path) => ExportCatalog.fileIdFromPath(path) == id,
        ),
        isEmpty,
      );
    });

    test(
      'a batch with one unreadable directory deletes nothing and leaves other '
      'ids, 123abc.wav and .quarantine alone',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        const id = 1800000092;
        const otherId = 1800000093;
        const lockedId = 1800000094;
        // The readable selection comes first: it must not be unlinked just
        // because a later path in the same batch cannot be enumerated.
        final selected = write('${id}_B.wav', bytes: 5);
        final selectedOpus = write('${id}_A.opus', bytes: 3);
        final selectedOgg = write('${id}_A.ogg', bytes: 4);
        final otherOpus = write('$otherId.opus');
        final otherWav = write('${otherId}_Other.wav');
        final otherOgg = write('${otherId}_Other.ogg');
        final lookalike = write('123abc.wav');
        final quarantine = Directory(p.join(exports.path, '.quarantine'));
        await quarantine.create();
        final quarantinedOpus = File(p.join(quarantine.path, '$id.opus'))
          ..writeAsBytesSync([0x31]);
        final quarantinedOgg = File(p.join(quarantine.path, '${id}_A.ogg'))
          ..writeAsBytesSync([0x32]);

        final locked = Directory(p.join(root.root.path, 'locked_exports'));
        await locked.create();
        final lockedOpus = File(p.join(locked.path, '$lockedId.opus'))
          ..writeAsBytesSync([0x41, 0x42, 0x43]);
        final lockedOgg = File(p.join(locked.path, '$lockedId.ogg'))
          ..writeAsBytesSync([0x44]);

        final controller = controllerFor([selected.path, lockedOpus.path]);
        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await withUnreadableDirectory(
          locked,
          () => controller.deleteLocalExports([selected.path, lockedOpus.path]),
        );

        // The whole batch is refused: zero files, zero catalogue changes.
        expect(result.deleted, 0);
        expect(result.failed, hasLength(2));
        final failureText = result.failed.join('\n');
        expect(failureText, contains(p.basename(selected.path)));
        expect(failureText, contains(p.basename(lockedOpus.path)));
        for (final entry in result.failed) {
          expectExportDirAccessRefusal(entry);
        }
        expectExportDirAccessRefusal(controller.errorMessage);
        for (final file in [
          selected,
          selectedOpus,
          selectedOgg,
          lockedOpus,
          lockedOgg,
          otherOpus,
          otherWav,
          otherOgg,
          lookalike,
          quarantinedOpus,
          quarantinedOgg,
        ]) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
        expect(selected.lengthSync(), 5);
        expect(lockedOpus.readAsBytesSync(), [0x41, 0x42, 0x43]);
        expect(quarantinedOpus.readAsBytesSync(), [0x31]);
        expect(quarantinedOgg.readAsBytesSync(), [0x32]);
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        // The finally restored 0700 on the directory that blocked the batch.
        expect(
          locked.listSync().map((entity) => p.basename(entity.path)),
          contains(p.basename(lockedOpus.path)),
        );
        expectNoDeleteProbeLeftovers(exports);
        expectNoDeleteProbeLeftovers(locked);

        // Once every directory is readable the same batch deletes both ids
        // and still leaves the unrelated names and quarantine content alone.
        final retried = await controller.deleteLocalExports([
          selected.path,
          lockedOpus.path,
        ]);

        expect(retried.deleted, 2);
        expect(retried.failed, isEmpty);
        for (final file in [
          selected,
          selectedOpus,
          selectedOgg,
          lockedOpus,
          lockedOgg,
        ]) {
          expect(file.existsSync(), isFalse, reason: file.path);
        }
        for (final file in [
          otherOpus,
          otherWav,
          otherOgg,
          lookalike,
          quarantinedOpus,
          quarantinedOgg,
        ]) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
        expect(quarantinedOpus.readAsBytesSync(), [0x31]);
        expect(quarantinedOgg.readAsBytesSync(), [0x32]);
        expect(controller.exportedPaths, isEmpty);
        expect(controller.localPathsByFileId, isEmpty);
      },
    );

    test('an unreadable path-only row refuses the whole batch and keeps the '
        'readable id claim and pending delete', () async {
      if (skipUnlessDirectoryPermissionsEnforced()) return;
      const normalId = 1800000201;
      final normalOpus = write('$normalId.opus', bytes: 3);
      final normalOgg = write('$normalId.ogg', bytes: 4);
      final locked = Directory(
        p.join(root.root.path, 'locked_path_only_exports'),
      );
      await locked.create();
      final pathOnly = File(p.join(locked.path, '99999999999999999999.opus'))
        ..writeAsBytesSync([0x61, 0x62, 0x63]);

      final controller = controllerFor([normalOpus.path, pathOnly.path]);
      // The readable id is resolved before the path-only row throws. Its
      // claim/pending must still be untouched by the whole-batch refusal.
      controller
        ..seedOfflineDeleteClaimForTesting(
          fileId: normalId,
          opusPath: normalOpus.path,
          manifestBytes: normalOpus.lengthSync(),
        )
        ..seedPendingDeviceDeleteForTesting(
          fileId: normalId,
          opusPath: normalOpus.path,
        );
      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 1);
      final beforePaths = List<String>.from(controller.exportedPaths);
      final beforeIndex = Map<int, String>.from(controller.localPathsByFileId);

      final result = await withUnreadableDirectory(
        locked,
        () => controller.deleteLocalExports([normalOpus.path, pathOnly.path]),
      );

      // Neither the readable id nor the path-only row is deleted.
      expect(result.deleted, 0);
      expect(result.failed, hasLength(2));
      final failureText = result.failed.join('\n');
      expect(failureText, contains(p.basename(normalOpus.path)));
      expect(failureText, contains(p.basename(pathOnly.path)));
      for (final entry in result.failed) {
        expectExportDirAccessRefusal(entry);
      }
      expectExportDirAccessRefusal(controller.errorMessage);
      expect(normalOpus.lengthSync(), 3);
      expect(normalOgg.lengthSync(), 4);
      expect(pathOnly.readAsBytesSync(), [0x61, 0x62, 0x63]);
      expect(controller.exportedPaths, beforePaths);
      expect(Map<int, String>.from(controller.localPathsByFileId), beforeIndex);
      // The refusal precedes the revoke: the claim and queued delete are
      // still exactly what the caller seeded.
      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 1);
      expect(controller.pendingDeviceDeleteIds, [normalId]);
      expect(controller.deviceDeleteStatusForFileId(normalId), isNull);
      expectNoDeleteProbeLeftovers(exports);
      expectNoDeleteProbeLeftovers(locked);

      // Restored 0700: deleting the path-only row touches no other id and
      // cannot revoke the readable id's device-delete state.
      final retried = await controller.deleteLocalExports([pathOnly.path]);

      expect(retried.deleted, 1);
      expect(retried.failed, isEmpty);
      expect(pathOnly.existsSync(), isFalse);
      expect(normalOpus.existsSync(), isTrue);
      expect(normalOgg.existsSync(), isTrue);
      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 1);
      expect(controller.pendingDeviceDeleteIds, [normalId]);
      expect(controller.deviceDeleteStatusForFileId(normalId), isNull);
      expect(controller.localPathsByFileId[normalId], normalOpus.path);
      expect(controller.exportedPaths, [normalOpus.path]);
    });
  });

  group('when the exports directory is readable but not searchable', () {
    // `chmod 600/400/640` keeps readdir (the entry names stay visible) but
    // removes write+search, so every stat, create and unlink inside fails with
    // EACCES. `File.exists()` answers false for the present files, which is
    // exactly the state the old loop counted as a successful delete.
    const idsByMode = {'600': 1800000401, '400': 1800000402, '640': 1800000403};

    for (final mode in idsByMode.keys) {
      test('mode $mode refuses the whole id and keeps its files, claim and '
          'pending device delete', () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        final id = idsByMode[mode]!;
        final opus = write('$id.opus', bytes: 3);
        final wav = write('$id.wav', bytes: 4);
        final ogg = write('$id.ogg', bytes: 5);

        final controller = RecorderController(loadPersistedState: false);
        addTearDown(controller.dispose);
        await controller.refreshLocalFiles();

        // The scan puts one row for the id in the catalogue and prefers the
        // WAV; the `.ogg` is a regenerable sidecar, not a catalogue row.
        expect(controller.localLibraryLoadFailed, isFalse);
        expect(controller.localPathsByFileId[id], wav.path);
        expect(controller.exportedPaths, [wav.path]);
        expect(ExportCatalog.isSupportedExportPath('$id.ogg'), isFalse);

        seedClaimAndPendingDeviceDelete(
          controller,
          fileId: id,
          opusPath: opus.path,
        );
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);

        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await withReadableButUnsearchableDirectory(
          exports,
          mode,
          () async {
            final refused = await controller.deleteLocalExports([opus.path]);
            // Names stay listable while search fails; that is why an
            // exists()-gated unlink looked successful before the pre-check.
            expect(
              exports
                  .listSync(followLinks: false)
                  .map((entity) => p.basename(entity.path)),
              containsAll([
                p.basename(opus.path),
                p.basename(wav.path),
                p.basename(ogg.path),
              ]),
            );
            expectNoDeleteProbeLeftovers(exports);
            return refused;
          },
        );

        expect(result.deleted, 0);
        expect(result.failed, hasLength(1));
        expect(result.failed.single, contains(p.basename(opus.path)));
        expectExportDirAccessRefusal(result.failed.single);
        expectExportDirAccessRefusal(controller.errorMessage);
        // The restored bytes prove nothing was unlinked or truncated.
        expect(opus.readAsBytesSync(), List<int>.filled(3, 0x5a));
        expect(wav.readAsBytesSync(), List<int>.filled(4, 0x5a));
        expect(ogg.readAsBytesSync(), List<int>.filled(5, 0x5a));
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [id]);
        expect(controller.deviceDeleteStatusForFileId(id), isNull);
        expectNoDeleteProbeLeftovers(exports);

        // 0700 restored: a refresh must still list the id, then the same
        // selection deletes the row and every sidecar and clears the claim.
        await controller.refreshLocalFiles();
        expect(controller.localLibraryLoadFailed, isFalse);
        expect(controller.localPathsByFileId[id], wav.path);

        final retried = await controller.deleteLocalExports([opus.path]);

        expect(retried.deleted, 1);
        expect(retried.failed, isEmpty);
        expect(controller.errorMessage, isNull);
        expect(controller.statusMessage, '已删除 1 个本地录音');
        for (final file in [opus, wav, ogg]) {
          expect(file.existsSync(), isFalse, reason: file.path);
        }
        expect(controller.offlineDeleteClaimCount, 0);
        expect(controller.pendingDeviceDeleteCount, 0);
        expect(controller.pendingDeviceDeleteIds, isEmpty);
        expect(controller.exportedPaths, isEmpty);
        expect(controller.localPathsByFileId, isEmpty);
        expectNoDeleteProbeLeftovers(exports);
      });
    }

    test(
      'an oversized path-only row is refused under mode 600 and deletes after '
      '0700 is restored without touching the normal id',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        const pathOnlyName = '99999999999999999999.opus';
        const normalId = 1800000411;
        final pathOnly = write(pathOnlyName, bytes: 3);
        final pathOnlyWav = write('99999999999999999999.wav', bytes: 4);
        final normalOpus = write('$normalId.opus', bytes: 5);
        final normalWav = write('$normalId.wav', bytes: 6);
        final normalOgg = write('$normalId.ogg', bytes: 7);

        expect(ExportCatalog.isSupportedExportPath(pathOnlyName), isTrue);
        expect(ExportCatalog.fileIdFromPath(pathOnly.path), isNull);

        final controller = RecorderController(loadPersistedState: false);
        addTearDown(controller.dispose);
        await controller.refreshLocalFiles();
        expect(controller.localLibraryLoadFailed, isFalse);
        // Both rows are listed: the path-only row has no id to collapse, and
        // the normal id keeps its WAV row.
        expect(controller.exportedPaths, contains(pathOnly.path));
        expect(controller.localPathsByFileId[normalId], normalWav.path);

        seedClaimAndPendingDeviceDelete(
          controller,
          fileId: normalId,
          opusPath: normalOpus.path,
        );
        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await withReadableButUnsearchableDirectory(
          exports,
          '600',
          () async {
            final refused = await controller.deleteLocalExports([
              pathOnly.path,
            ]);
            expect(
              exports
                  .listSync(followLinks: false)
                  .map((entity) => p.basename(entity.path)),
              containsAll([
                pathOnlyName,
                '99999999999999999999.wav',
                '$normalId.opus',
                '$normalId.wav',
                '$normalId.ogg',
              ]),
            );
            expectNoDeleteProbeLeftovers(exports);
            return refused;
          },
        );

        expect(result.deleted, 0);
        expect(result.failed, hasLength(1));
        expect(result.failed.single, contains(pathOnlyName));
        expectExportDirAccessRefusal(result.failed.single);
        expectExportDirAccessRefusal(controller.errorMessage);
        expect(pathOnly.lengthSync(), 3);
        expect(pathOnlyWav.lengthSync(), 4);
        expect(normalOpus.lengthSync(), 5);
        expect(normalWav.lengthSync(), 6);
        expect(normalOgg.lengthSync(), 7);
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        // The refusal runs before the device-delete lock: the unrelated
        // normal id keeps its claim and queued delete exactly as seeded.
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [normalId]);
        expect(controller.deviceDeleteStatusForFileId(normalId), isNull);
        expectNoDeleteProbeLeftovers(exports);

        // With search access back the path-only row itself deletes; the
        // same-prefix WAV and the normal id are not part of an id-less row.
        final retried = await controller.deleteLocalExports([pathOnly.path]);

        expect(retried.deleted, 1);
        expect(retried.failed, isEmpty);
        expect(controller.errorMessage, isNull);
        expect(pathOnly.existsSync(), isFalse);
        expect(pathOnlyWav.existsSync(), isTrue);
        for (final file in [normalOpus, normalWav, normalOgg]) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [normalId]);
        expect(controller.deviceDeleteStatusForFileId(normalId), isNull);
        expect(controller.localPathsByFileId[normalId], normalWav.path);
        // The selected `.opus` row is gone; the same-prefix `.wav` is its own
        // id-less catalogue row, not a derivative of the deleted selection.
        expect(controller.exportedPaths, [normalWav.path, pathOnlyWav.path]);
        expectNoDeleteProbeLeftovers(exports);
      },
    );

    test(
      'a two-row batch that includes a read-only (0500) directory deletes '
      'nothing, including the writable row, and leaves the catalogue intact',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        const lockedId = 1800000421;
        const writableId = 1800000422;
        final locked = Directory(p.join(root.root.path, 'locked_exports_500'));
        await locked.create();
        final lockedOpus = File(p.join(locked.path, '$lockedId.opus'))
          ..writeAsBytesSync([1, 2, 3]);
        final lockedWav = File(p.join(locked.path, '$lockedId.wav'))
          ..writeAsBytesSync([4, 5]);
        final lockedOgg = File(p.join(locked.path, '$lockedId.ogg'))
          ..writeAsBytesSync([6]);
        final writableOpus = write('$writableId.opus', bytes: 7);
        final writableWav = write('$writableId.wav', bytes: 8);
        final writableOgg = write('$writableId.ogg', bytes: 9);

        final controller = controllerFor([lockedOpus.path, writableOpus.path]);
        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );

        final result = await withUnwritableDirectory(
          locked,
          () => controller.deleteLocalExports([
            lockedOpus.path,
            writableOpus.path,
          ]),
        );

        // The whole batch is refused, not just the locked row: before the
        // write/search pre-check the writable row was unlinked while the
        // read-only row failed, which the old batch reported as a partial
        // success. Now both failures are reported and nothing is unlinked.
        expect(result.deleted, 0);
        expect(result.failed, hasLength(2));
        final failureText = result.failed.join('\n');
        expect(failureText, contains(p.basename(lockedOpus.path)));
        expect(failureText, contains(p.basename(writableOpus.path)));
        for (final entry in result.failed) {
          expectExportDirAccessRefusal(entry);
        }
        expectExportDirAccessRefusal(controller.errorMessage);
        expect(lockedOpus.readAsBytesSync(), [1, 2, 3]);
        expect(lockedWav.readAsBytesSync(), [4, 5]);
        expect(lockedOgg.readAsBytesSync(), [6]);
        expect(writableOpus.readAsBytesSync(), List<int>.filled(7, 0x5a));
        expect(writableWav.lengthSync(), 8);
        expect(writableOgg.lengthSync(), 9);
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        expectNoDeleteProbeLeftovers(exports);
        expectNoDeleteProbeLeftovers(locked);

        // Restoring 0700 makes the same batch succeed for both rows.
        final retried = await controller.deleteLocalExports([
          lockedOpus.path,
          writableOpus.path,
        ]);

        expect(retried.deleted, 2);
        expect(retried.failed, isEmpty);
        expect(controller.errorMessage, isNull);
        for (final file in [
          lockedOpus,
          lockedWav,
          lockedOgg,
          writableOpus,
          writableWav,
          writableOgg,
        ]) {
          expect(file.existsSync(), isFalse, reason: file.path);
        }
        expect(controller.exportedPaths, isEmpty);
        expect(controller.localPathsByFileId, isEmpty);
        expectNoDeleteProbeLeftovers(exports);
        expectNoDeleteProbeLeftovers(locked);
      },
    );
  });

  test('a .part survives delete while a WAV conversion owns the id', () async {
    const id = 1800000081;
    final opus = write('${id}_Take.opus');
    final stemPart = write('${id}_Take.wav.part');
    final canonicalPart = write('$id.opus.part');
    final ogg = write('${id}_Take.ogg');
    final converterStarted = Completer<void>();
    final conversionResult = Completer<String>();
    final controller = RecorderController(
      loadPersistedState: false,
      wavConverter: (_) {
        if (!converterStarted.isCompleted) converterStarted.complete();
        return conversionResult.future;
      },
    );
    addTearDown(controller.dispose);
    controller.exportedPaths = [opus.path];
    controller.localPathsByFileId[id] = opus.path;

    final conversion = controller.debugConvertExportToWav(opus.path);
    // The converter has been entered, so the controller owns an in-flight
    // conversion for this id (and its `.part` writer) at the next delete.
    await converterStarted.future;

    final first = await controller.deleteLocalExports([opus.path]);

    expect(first.deleted, 1);
    expect(first.failed, isEmpty);
    expect(opus.existsSync(), isFalse);
    expect(ogg.existsSync(), isFalse);
    expect(stemPart.existsSync(), isTrue);
    expect(canonicalPart.existsSync(), isTrue);

    conversionResult.complete(p.join(exports.path, '${id}_Take.wav'));
    await conversion;

    // The writer is gone now, so the second delete may remove its scratch.
    final second = await controller.deleteLocalExports([opus.path]);

    expect(second.deleted, 1);
    expect(second.failed, isEmpty);
    expect(stemPart.existsSync(), isFalse);
    expect(canonicalPart.existsSync(), isFalse);
  });

  group('rename', () {
    test(
      'renaming an Opus export removes the old stem OGG cache and its tmp',
      () async {
        const id = 1800000021;
        final old = write('${id}_Old.opus');
        final oldOgg = write('${id}_Old.ogg');
        final oldOggTmp = write('${id}_Old.ogg.tmp.7');
        // Neither a WAV of the same stem nor a legacy `.opus.bin.ogg` is the
        // sidecar of this Opus source, so both must survive the rename.
        final oldWav = write('${id}_Old.wav');
        final oldBinOgg = write('${id}_Old.opus.bin.ogg');
        final otherOgg = write('${id + 1}_Old.ogg');
        final controller = controllerFor([old.path]);

        final result = await controller.renameLocalExport(old.path, 'New');

        final newPath = p.join(exports.path, '${id}_New.opus');
        expect(result, newPath);
        expect(controller.statusMessage, '已重命名为 ${id}_New.opus');
        expect(File(newPath).existsSync(), isTrue);
        expect(old.existsSync(), isFalse);
        expect(oldOgg.existsSync(), isFalse);
        expect(oldOggTmp.existsSync(), isFalse);
        expect(oldWav.existsSync(), isTrue);
        expect(oldBinOgg.existsSync(), isTrue);
        expect(otherOgg.existsSync(), isTrue);
        expect(controller.exportedPaths, [newPath]);
        expect(controller.localPathsByFileId[id], newPath);
      },
    );

    test(
      'renaming a legacy .opus.bin removes its appended OGG cache',
      () async {
        const id = 1800000022;
        final old = write('${id}_Old.opus.bin');
        final oldOgg = write('${id}_Old.opus.bin.ogg');
        final oldOggTmp = write('${id}_Old.opus.bin.ogg.tmp.2');
        final controller = controllerFor([old.path]);

        final result = await controller.renameLocalExportCore(old.path, 'New');

        final newPath = p.join(exports.path, '${id}_New.opus.bin');
        expect(result.failure, isNull);
        expect(result.newPath, newPath);
        expect(File(newPath).existsSync(), isTrue);
        expect(old.existsSync(), isFalse);
        expect(oldOgg.existsSync(), isFalse);
        expect(oldOggTmp.existsSync(), isFalse);
      },
    );

    test(
      'a WAV rename leaves the Opus export and its OGG cache alone',
      () async {
        const id = 1800000023;
        final oldWav = write('${id}_Old.wav');
        final siblingOpus = write('${id}_Old.opus');
        final siblingOgg = write('${id}_Old.ogg');
        final controller = controllerFor([oldWav.path]);

        final result = await controller.renameLocalExportCore(
          oldWav.path,
          'New',
        );

        final newWav = p.join(exports.path, '${id}_New.wav');
        expect(result.failure, isNull);
        expect(result.newPath, newWav);
        expect(File(newWav).existsSync(), isTrue);
        expect(oldWav.existsSync(), isFalse);
        // A `.wav` owns no sidecar; the `.ogg` belongs to the sibling Opus.
        expect(siblingOpus.existsSync(), isTrue);
        expect(siblingOgg.existsSync(), isTrue);
        expect(controller.exportedPaths, [newWav]);
      },
    );
  });

  test('deleting id 123 does not match 123abc or a longer id', () async {
    final selected = write('123.opus');
    final lookalikes = <File>[
      write('123abc.wav'),
      write('123x.opus'),
      write('1234.opus'),
      write('123.opus.bak'),
      write('123.txt'),
    ];
    final controller = controllerFor([selected.path, lookalikes[2].path]);

    final result = await controller.deleteLocalExports([selected.path]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(selected.existsSync(), isFalse);
    for (final file in lookalikes) {
      expect(file.existsSync(), isTrue, reason: file.path);
    }
    expect(controller.exportedPaths, [lookalikes[2].path]);
    expect(controller.localPathsByFileId[1234], lookalikes[2].path);
    expect(controller.localPathsByFileId.containsKey(123), isFalse);
  });

  test('a leading-zero id is recognised: deleting the WAV row removes the Opus '
      'export and a refresh does not resurrect id 123', () async {
    final opus = write('00123.opus', bytes: 3);
    final wav = write('00123.wav', bytes: 4);
    // Canonical first-level quarantine spelling for the same digits. It is
    // not a supported export row and must survive a sibling delete.
    final canonicalQuarantine = write('00123.quarantined-1.opus', bytes: 5);
    expect(
      ExportCatalog.isSupportedExportPath('00123.quarantined-1.opus'),
      isFalse,
    );

    // Both names parse to 123; the one-row catalogue prefers the WAV.
    expect(ExportCatalog.fileIdFromPath(opus.path), 123);
    expect(ExportCatalog.fileIdFromPath(wav.path), 123);

    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    await controller.refreshLocalFiles();

    expect(controller.localLibraryLoadFailed, isFalse);
    expect(controller.localPathsByFileId[123], wav.path);

    final result = await controller.deleteLocalExports([wav.path]);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(wav.existsSync(), isFalse);
    expect(opus.existsSync(), isFalse);
    expect(
      canonicalQuarantine.existsSync(),
      isTrue,
      reason: 'canonical <digits>.quarantined- names stay excluded',
    );
    expect(controller.exportedPaths, isEmpty);
    expect(controller.localPathsByFileId.containsKey(123), isFalse);

    // The surviving quarantine-shaped name is not a supported export, so
    // the next scan cannot reintroduce the just-deleted id.
    await controller.refreshLocalFiles();
    expect(controller.localLibraryLoadFailed, isFalse);
    expect(controller.localPathsByFileId.containsKey(123), isFalse);
    expect(
      controller.exportedPaths.where(
        (path) => ExportCatalog.fileIdFromPath(path) == 123,
      ),
      isEmpty,
    );
  });

  test(
    'a leading-zero label containing .quarantined- is still an owned export',
    () async {
      final opus = write('00123_x.quarantined-1.opus', bytes: 3);
      final ogg = write('00123_x.quarantined-1.ogg', bytes: 4);
      expect(
        ExportCatalog.isSupportedExportPath('00123_x.quarantined-1.opus'),
        isTrue,
      );
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      await controller.refreshLocalFiles();

      expect(controller.localPathsByFileId[123], opus.path);

      final result = await controller.deleteLocalExports([opus.path]);

      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(opus.existsSync(), isFalse);
      expect(ogg.existsSync(), isFalse);
      expect(controller.exportedPaths, isEmpty);
      expect(controller.localPathsByFileId.containsKey(123), isFalse);
    },
  );

  test('a row whose export directory disappeared reports a stale row, not a '
      'permission problem', () async {
    final missing = Directory(p.join(exports.path, 'missing_exports'));
    expect(missing.existsSync(), isFalse);
    const normalId = 1800000301;
    final normalPath = p.join(missing.path, '$normalId.opus');
    final pathOnlyPath = p.join(missing.path, '99999999999999999999.opus');
    final controller = controllerFor([normalPath, pathOnlyPath]);
    final beforePaths = List<String>.from(controller.exportedPaths);
    final beforeIndex = Map<int, String>.from(controller.localPathsByFileId);

    void expectMissingRowRefusal(
      ({int deleted, List<String> failed}) result,
      String basename,
    ) {
      expect(result.deleted, 0);
      expect(result.failed, hasLength(1));
      expect(result.failed.single, contains(basename));
      expect(result.failed.single, contains('刷新'));
      expect(result.failed.single, contains('不存在'));
      expect(result.failed.single, isNot(contains('修复权限')));
      expect(controller.errorMessage, isNotNull);
      expect(controller.errorMessage, contains('刷新'));
      expect(controller.errorMessage, contains('不存在'));
      expect(controller.errorMessage, isNot(contains('修复权限')));
    }

    // Both the normal-id row and the oversized path-only row run the same
    // readability check, so both must say the row is stale.
    expectMissingRowRefusal(
      await controller.deleteLocalExports([normalPath]),
      p.basename(normalPath),
    );
    expectMissingRowRefusal(
      await controller.deleteLocalExports([pathOnlyPath]),
      p.basename(pathOnlyPath),
    );

    // Nothing was unlinked and the catalogue still holds the stale rows.
    expect(missing.existsSync(), isFalse);
    expect(controller.exportedPaths, beforePaths);
    expect(Map<int, String>.from(controller.localPathsByFileId), beforeIndex);
  });

  group('when the directory pre-check passes but individual deletes fail', () {
    // These cases exercise the path after the list+mode directory pre-check:
    // an ACL or a file flag can pass the check and still deny one unlink.
    // Such a per-path failure must keep that id's claim, pending device
    // delete, catalogue row and transcripts; it must not be mistaken for a
    // successful delete or revoke the device-delete intent early.

    test(
      'an ACL denying delete_child fails the id, leaves no probe, and deletes '
      'after the ACL is removed',
      () async {
        if (skipUnlessMacAclAndFileFlags()) return;
        const id = 1800000701;
        final opus = write('$id.opus', bytes: 3);
        final wav = write('$id.wav', bytes: 4);
        final ogg = write('$id.ogg', bytes: 5);
        final controller = controllerFor([wav.path]);
        seedClaimAndPendingDeviceDelete(
          controller,
          fileId: id,
          opusPath: opus.path,
        );
        seedTranscriptFor(controller, fileId: id, paths: [opus.path, wav.path]);

        final beforePaths = List<String>.from(controller.exportedPaths);
        final beforeIndex = Map<int, String>.from(
          controller.localPathsByFileId,
        );
        final beforeByPath = Map<String, String>.from(
          controller.transcriptsByPath,
        );
        final beforeById = Map<int, String>.from(
          controller.transcriptsByFileId,
        );

        final result = await withDirectoryAcl(
          exports,
          'everyone deny delete_child',
          () async {
            final refused = await controller.deleteLocalExports([opus.path]);
            // The ACL allows creating entries but denies unlinking them, so
            // an old create/delete probe would leave its scratch entry here.
            // This delete must not create one at all.
            expectNoDeleteProbeLeftovers(exports);
            return refused;
          },
        );

        expect(result.deleted, 0);
        expect(result.failed, hasLength(1));
        expect(result.failed.single, contains(p.basename(opus.path)));
        expect(result.failed.single, contains('无法删除'));
        expect(controller.errorMessage, isNotNull);
        expect(opus.readAsBytesSync(), List<int>.filled(3, 0x5a));
        expect(wav.readAsBytesSync(), List<int>.filled(4, 0x5a));
        expect(ogg.readAsBytesSync(), List<int>.filled(5, 0x5a));
        expect(controller.exportedPaths, beforePaths);
        expect(
          Map<int, String>.from(controller.localPathsByFileId),
          beforeIndex,
        );
        expect(controller.localPathsByFileId[id], wav.path);
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [id]);
        expect(controller.deviceDeleteStatusForFileId(id), isNull);
        expect(controller.transcriptsByPath, beforeByPath);
        expect(controller.transcriptsByFileId, beforeById);
        expectNoDeleteProbeLeftovers(exports);

        // `withDirectoryAcl` removed exactly this entry in `finally`: the same
        // selection deletes now and the deferred revoke records "kept".
        final retried = await controller.deleteLocalExports([opus.path]);

        expect(retried.deleted, 1);
        expect(retried.failed, isEmpty);
        expect(controller.errorMessage, isNull);
        expect(controller.statusMessage, '已删除 1 个本地录音');
        for (final file in [opus, wav, ogg]) {
          expect(file.existsSync(), isFalse, reason: file.path);
        }
        expect(controller.offlineDeleteClaimCount, 0);
        expect(controller.pendingDeviceDeleteCount, 0);
        expect(controller.pendingDeviceDeleteIds, isEmpty);
        expect(controller.exportedPaths, isEmpty);
        expect(controller.localPathsByFileId, isEmpty);
        expect(controller.transcriptsByPath, isEmpty);
        expect(controller.transcriptsByFileId, isEmpty);
        final status = controller.deviceDeleteStatusForFileId(id);
        expect(status?.stage, DeviceDeleteStage.kept);
        expect(status?.reason, DeviceDeleteReason.localIncomplete);
        expectNoDeleteProbeLeftovers(exports);
      },
    );

    test('an ACL denying add_subdirectory no longer refuses the delete and is '
        'removed afterwards', () async {
      if (skipUnlessMacAclAndFileFlags()) return;
      const id = 1800000711;
      final opus = write('$id.opus', bytes: 3);
      final wav = write('$id.wav', bytes: 4);
      final ogg = write('$id.ogg', bytes: 5);
      final controller = controllerFor([wav.path]);
      seedClaimAndPendingDeviceDelete(
        controller,
        fileId: id,
        opusPath: opus.path,
      );
      seedTranscriptFor(controller, fileId: id, paths: [opus.path, wav.path]);

      final result = await withDirectoryAcl(
        exports,
        'everyone deny add_subdirectory',
        () async {
          // Premise: the old directory probe created a temp *directory*,
          // which is exactly what this ACL forbids. A delete must not depend
          // on being able to create anything inside exports.
          expect(
            () => Directory(exports.path).createTempSync('.write-probe'),
            throwsA(isA<FileSystemException>()),
          );
          return controller.deleteLocalExports([opus.path]);
        },
      );

      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(controller.errorMessage, isNull);
      for (final file in [opus, wav, ogg]) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
      expect(controller.offlineDeleteClaimCount, 0);
      expect(controller.pendingDeviceDeleteCount, 0);
      expect(controller.pendingDeviceDeleteIds, isEmpty);
      expect(controller.exportedPaths, isEmpty);
      expect(controller.localPathsByFileId, isEmpty);
      expect(controller.transcriptsByPath, isEmpty);
      expect(controller.transcriptsByFileId, isEmpty);
      final status = controller.deviceDeleteStatusForFileId(id);
      expect(status?.stage, DeviceDeleteStage.kept);
      expect(status?.reason, DeviceDeleteReason.localIncomplete);
      expectNoDeleteProbeLeftovers(exports);

      // The exact ACE was removed by the helper's `finally`: creating a
      // subdirectory works again (and this probe is cleaned up).
      final restored = Directory(exports.path).createTempSync('.acl-removed');
      expect(restored.existsSync(), isTrue);
      restored.deleteSync();
    });

    test('a uchg file fails only its own id while the writable id deletes, and '
        'nouchg lets the retry finish', () async {
      if (skipUnlessMacAclAndFileFlags()) return;
      const aId = 1800000721;
      const bId = 1800000722;
      final aOpus = write('$aId.opus', bytes: 3);
      final aWav = write('$aId.wav', bytes: 4);
      final aOgg = write('$aId.ogg', bytes: 5);
      final bOpus = write('$bId.opus', bytes: 6);
      final bWav = write('$bId.wav', bytes: 7);
      final bOgg = write('$bId.ogg', bytes: 8);

      final controller = controllerFor([aWav.path, bWav.path]);
      seedClaimAndPendingDeviceDelete(
        controller,
        fileId: aId,
        opusPath: aOpus.path,
      );
      seedClaimAndPendingDeviceDelete(
        controller,
        fileId: bId,
        opusPath: bOpus.path,
      );
      seedTranscriptFor(
        controller,
        fileId: aId,
        paths: [aOpus.path, aWav.path],
      );
      seedTranscriptFor(
        controller,
        fileId: bId,
        paths: [bOpus.path, bWav.path],
      );
      expect(controller.offlineDeleteClaimCount, 2);
      expect(controller.pendingDeviceDeleteCount, 2);

      final result = await withImmutableFiles([
        bOpus,
        bWav,
        bOgg,
      ], () => controller.deleteLocalExports([aOpus.path, bOpus.path]));

      // A keeps the batch usable; only the immutable id fails, and its
      // failure must not be reported as a batch-wide refusal.
      expect(result.deleted, 1);
      expect(result.failed, hasLength(1));
      expect(result.failed.single, contains(p.basename(bOpus.path)));
      expect(result.failed.single, contains('无法删除'));
      for (final file in [aOpus, aWav, aOgg]) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
      // A's delete intent was revoked (device copy kept); B's is untouched.
      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 1);
      expect(controller.pendingDeviceDeleteIds, [bId]);
      final statusA = controller.deviceDeleteStatusForFileId(aId);
      expect(statusA?.stage, DeviceDeleteStage.kept);
      expect(statusA?.reason, DeviceDeleteReason.localIncomplete);
      expect(controller.deviceDeleteStatusForFileId(bId), isNull);
      // B's three immutable files, catalogue row, claim/pending and both
      // transcript projections survive.
      expect(bOpus.readAsBytesSync(), List<int>.filled(6, 0x5a));
      expect(bWav.readAsBytesSync(), List<int>.filled(7, 0x5a));
      expect(bOgg.readAsBytesSync(), List<int>.filled(8, 0x5a));
      expect(controller.exportedPaths, [bWav.path]);
      expect(controller.localPathsByFileId.containsKey(aId), isFalse);
      expect(controller.localPathsByFileId[bId], bWav.path);
      expect(controller.transcriptsByPath[aOpus.path], isNull);
      expect(controller.transcriptsByPath[aWav.path], isNull);
      expect(controller.transcriptsByFileId[aId], isNull);
      expect(
        controller.transcriptsByPath[bOpus.path],
        'text:$bId:${p.basename(bOpus.path)}',
      );
      expect(
        controller.transcriptsByPath[bWav.path],
        'text:$bId:${p.basename(bWav.path)}',
      );
      expect(controller.transcriptsByFileId[bId], 'text:$bId');
      expectNoDeleteProbeLeftovers(exports);

      // `withImmutableFiles` cleared uchg in `finally`; the retry deletes B
      // and revokes its retained claim/pending.
      final retried = await controller.deleteLocalExports([bOpus.path]);

      expect(retried.deleted, 1);
      expect(retried.failed, isEmpty);
      for (final file in [bOpus, bWav, bOgg]) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
      expect(controller.offlineDeleteClaimCount, 0);
      expect(controller.pendingDeviceDeleteCount, 0);
      expect(controller.pendingDeviceDeleteIds, isEmpty);
      expect(controller.exportedPaths, isEmpty);
      expect(controller.localPathsByFileId, isEmpty);
      expect(controller.transcriptsByPath, isEmpty);
      expect(controller.transcriptsByFileId, isEmpty);
      final statusB = controller.deviceDeleteStatusForFileId(bId);
      expect(statusB?.stage, DeviceDeleteStage.kept);
      expect(statusB?.reason, DeviceDeleteReason.localIncomplete);
    });

    test(
      'a chmod 600 landing mid-batch fails the trailing target and keeps its '
      'file, claim, catalogue row and transcript after 0700 is restored',
      () async {
        if (skipUnlessDirectoryPermissionsEnforced()) return;
        const targetId = 1800000801;
        const fillerCount = 400;
        final fillers = <String>[];
        for (var index = 0; index < fillerCount; index++) {
          final id = 1800100000 + index;
          fillers.add(write('$id.opus').path);
        }
        final targetOpus = write('$targetId.opus', bytes: 3);
        final targetWav = write('$targetId.wav', bytes: 4);
        final targetOgg = write('$targetId.ogg', bytes: 5);
        final targetOpusText = 'text:$targetId:${p.basename(targetOpus.path)}';
        final targetWavText = 'text:$targetId:${p.basename(targetWav.path)}';

        final controller = controllerFor([...fillers, targetWav.path]);
        seedClaimAndPendingDeviceDelete(
          controller,
          fileId: targetId,
          opusPath: targetOpus.path,
        );
        seedTranscriptFor(
          controller,
          fileId: targetId,
          paths: [targetOpus.path, targetWav.path],
        );

        // The sentinel can disappear only inside the unlink loop, so this
        // chmod lands after the list+stat pre-check, while hundreds of
        // selected paths are still queued; the target is selected last.
        final sentinel = File(fillers[100]);
        var batchDone = false;
        final watcher = () async {
          while (sentinel.existsSync()) {
            if (batchDone) return;
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          if (batchDone) return;
          Process.runSync('chmod', ['600', exports.path]);
        }();

        late final ({int deleted, List<String> failed}) result;
        try {
          result = await controller.deleteLocalExports([
            ...fillers,
            targetOpus.path,
          ]);
        } finally {
          batchDone = true;
          await watcher;
          Process.runSync('chmod', ['700', exports.path]);
        }

        // A real TOCTOU: part of the batch succeeded before the directory lost
        // search access, but the target and its queued successors failed.
        expect(result.deleted, greaterThan(0));
        expect(result.deleted, lessThan(fillerCount + 1));
        expect(result.failed, isNotEmpty);
        expect(
          result.failed.length,
          fillerCount + 1 - result.deleted,
          reason: 'every selected path is either deleted or failed',
        );
        expect(
          result.failed.any(
            (line) => line.contains(p.basename(targetOpus.path)),
          ),
          isTrue,
          reason: 'the target must fail once the directory lost search access',
        );
        expect(targetOpus.readAsBytesSync(), List<int>.filled(3, 0x5a));
        expect(targetWav.readAsBytesSync(), List<int>.filled(4, 0x5a));
        expect(targetOgg.readAsBytesSync(), List<int>.filled(5, 0x5a));
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [targetId]);
        expect(controller.deviceDeleteStatusForFileId(targetId), isNull);
        expect(controller.exportedPaths, contains(targetWav.path));
        expect(controller.localPathsByFileId[targetId], targetWav.path);
        expect(controller.transcriptsByPath[targetOpus.path], targetOpusText);
        expect(controller.transcriptsByPath[targetWav.path], targetWavText);
        expect(controller.transcriptsByFileId[targetId], 'text:$targetId');
        expectNoDeleteProbeLeftovers(exports);

        // 0700 is back: the target row was never removed, so a fresh scan must
        // list it again (not resurrect a deleted row and not lose this one).
        await controller.refreshLocalFiles();
        expect(controller.localLibraryLoadFailed, isFalse);
        expect(controller.exportedPaths, contains(targetWav.path));
        expect(controller.localPathsByFileId[targetId], targetWav.path);
        expect(controller.offlineDeleteClaimCount, 1);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.transcriptsByPath[targetWav.path], targetWavText);
        expect(controller.transcriptsByFileId[targetId], 'text:$targetId');
        expectNoDeleteProbeLeftovers(exports);
      },
    );
  });
}
