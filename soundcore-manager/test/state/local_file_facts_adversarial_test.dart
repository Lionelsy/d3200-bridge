// Adversarial filesystem changes and stat-budget boundaries for the local
// export facts snapshot.
//
// Reads run through the controller's public entry points while test counters
// observe directory stats, per-file stats and candidate probes. The snapshot
// must normalize directories, fail closed for a missing directory, re-verify
// inexact candidates at most once per entry, and let safety reads bypass stale
// snapshot facts.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory exports;
  late RecorderController c;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_local_facts_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    await exports.create(recursive: true);
    c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
  });

  tearDown(() async {
    if (await exports.exists()) await exports.delete(recursive: true);
  });

  File writeOpus(int id, int frames) {
    final file = File(p.join(exports.path, '$id.opus'));
    file.writeAsBytesSync(Uint8List(frames * opusFrameBytes), flush: true);
    return file;
  }

  test('two inexact candidates in one read entry each get one verification '
      'stat and keep probe counting', () async {
    final a = File(p.join(exports.path, '601.opus'))
      ..writeAsBytesSync(Uint8List(opusFrameBytes - 1), flush: true);
    final b = File(p.join(exports.path, '602.opus'))
      ..writeAsBytesSync(Uint8List(opusFrameBytes - 1), flush: true);
    // Install the directory snapshot first so the measured reads are warm.
    await c.refreshLocalFiles();
    c.files = [_entry(601, frames: 1), _entry(602, frames: 1)];
    c.localPathsByFileId[601] = a.path;
    c.localPathsByFileId[602] = b.path;

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles.map((entry) => entry.fileId), [601, 602]);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 2,
        reason: 'at most one verification stat per inexact candidate');
    expect(c.localFileFactsProbeCountForTesting - probe0, 2);

    // Repeating the list read performs the same per-entry verification
    // budget, never accumulating more stats per row.
    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles.map((entry) => entry.fileId), [601, 602]);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 2);
    expect(c.localFileFactsProbeCountForTesting - probe1, 2);

    // A single-row read entry verifies only that candidate.
    final dir2 = c.localDirStatCountForTesting;
    final file2 = c.localFileStatCountForTesting;
    final probe2 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(601), isFalse);
    expect(c.localDirStatCountForTesting - dir2, 1);
    expect(c.localFileStatCountForTesting - file2, 1);
    expect(c.localFileFactsProbeCountForTesting - probe2, 1);
  });

  test('a warm directory snapshot reuses entries but sees external delete, '
      'create and rename changes', () async {
    final file = writeOpus(611, 1);
    c.files = [_entry(611, frames: 1)];
    c.localPathsByFileId[611] = file.path;
    expect(c.hasLocalExportCopy(611), isTrue);

    // Warm read: one dir stat, zero file stats.
    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    expect(c.hasLocalExportCopy(611), isTrue);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0);

    // External deletion is detected by the directory change key.
    await Future<void>.delayed(const Duration(milliseconds: 2));
    file.deleteSync();
    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    expect(c.hasLocalExportCopy(611), isFalse);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 0,
        reason: 'rebuilding an empty directory stats no files');

    // Recreate the exact bytes; the next read sees it.
    await Future<void>.delayed(const Duration(milliseconds: 2));
    File(file.path).writeAsBytesSync(
      Uint8List(opusFrameBytes),
      flush: true,
    );
    expect(c.hasLocalExportCopy(611), isTrue);

    // Rename away: the old path no longer resolves.
    await Future<void>.delayed(const Duration(milliseconds: 2));
    final renamed = File(file.path)
        .renameSync(p.join(exports.path, '611_moved.opus'))
        .path;
    expect(c.hasLocalExportCopy(611), isFalse);
    c.localPathsByFileId[611] = renamed;
    expect(c.hasLocalExportCopy(611), isTrue);
  });

  test('a directory that vanishes after a warm snapshot fails closed without '
      'per-row file stats and recovers when recreated', () async {
    final dir = Directory(p.join(_root.root.path, 'late_exports'));
    c.files = [_entry(621, frames: 1), _entry(622, frames: 1)];
    c.localPathsByFileId[621] = p.join(dir.path, '621.opus');
    c.localPathsByFileId[622] = p.join(dir.path, '622.opus');

    final file0 = c.localFileStatCountForTesting;
    expect(c.unexportedFiles.map((entry) => entry.fileId), [621, 622]);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'a missing directory never falls back to per-row stats');

    await dir.create(recursive: true);
    File(p.join(dir.path, '621.opus')).writeAsBytesSync(
      Uint8List(opusFrameBytes),
      flush: true,
    );
    expect(c.hasLocalExportCopy(621), isTrue);
    expect(c.hasLocalExportCopy(622), isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    await dir.delete(recursive: true);
    final file1 = c.localFileStatCountForTesting;
    expect(c.hasLocalExportCopy(621), isFalse);
    expect(c.localFileStatCountForTesting - file1, 0);
  });

  test('paths with dot-dot segments share the normalized directory snapshot',
      () {
    final first = writeOpus(631, 1);
    final second = writeOpus(632, 1);
    c.files = [_entry(631, frames: 1), _entry(632, frames: 1)];
    c.localPathsByFileId[631] = first.path;
    c.localPathsByFileId[632] = p.join(
      exports.path,
      '..',
      p.basename(exports.path),
      '632.opus',
    );

    // One list read entry covers both paths: one normalized directory stat
    // and one cold snapshot stat per listed file.
    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir0, 1,
        reason: 'both paths resolve to the same normalized directory');
    expect(c.localFileStatCountForTesting - file0, 2);

    // The next read entry reuses the snapshot with a single directory stat.
    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 0);
    expect(c.localFileFactsProbeCountForTesting - probe1, 2);
    expect(File(second.path).existsSync(), isTrue);
  });

  test('an in-place truncation is caught by the fresh safety read and after '
      'explicit invalidation', () async {
    final file = writeOpus(641, 2);
    c.files = [_entry(641, frames: 2)];
    c.localPathsByFileId[641] = file.path;
    expect(c.hasLocalExportCopy(641), isTrue);

    // Same file, same directory entry timestamps: truncate the bytes in place.
    file.writeAsBytesSync(Uint8List(opusFrameBytes), flush: true);

    expect(c.hasLocalExportCopyFresh(641), isFalse,
        reason: 'fresh safety reads must bypass the directory snapshot');

    c.invalidateLocalFileFactsForTesting();
    expect(c.hasLocalExportCopy(641), isFalse,
        reason: 'explicit invalidation rebuilds the snapshot');
  });

  test('fresh WAV verification rereads the header even when length and mtime '
      'are unchanged', () async {
    final valid = wavForOpus(opusFrameBytes);
    final file = File(p.join(exports.path, '651.wav'));
    final modified = DateTime(2026, 1, 1, 12);
    file
      ..writeAsBytesSync(valid, flush: true)
      ..setLastModifiedSync(modified);
    c.files = [_entry(651, frames: 1)];
    c.localPathsByFileId[651] = file.path;
    expect(c.hasLocalExportCopy(651), isTrue);

    final altered = Uint8List.fromList(valid);
    final data = ByteData.sublistView(altered);
    data.setUint32(28, 48000, Endian.little);
    file
      ..writeAsBytesSync(altered, flush: true)
      ..setLastModifiedSync(modified);

    expect(c.hasLocalExportCopyFresh(651), isFalse,
        reason: 'fresh must not trust the cached WAV header');
    c.invalidateLocalFileFactsForTesting();
    expect(c.hasLocalExportCopy(651), isFalse);
  });

  test('a kept path outside the directory scan is installed into the snapshot '
      'and resolves without a per-row stat', () async {
    const id = 671;
    final targets = Directory(p.join(_root.root.path, 'kept_link_targets_671'));
    if (await targets.exists()) await targets.delete(recursive: true);
    await targets.create(recursive: true);
    final target = File(p.join(targets.path, '$id.opus'))
      ..writeAsBytesSync(Uint8List(opusFrameBytes), flush: true);
    final link = Link(p.join(exports.path, '$id.opus'))
      ..createSync(target.path);
    addTearDown(() async {
      try {
        if (link.existsSync()) link.deleteSync();
      } catch (_) {}
      try {
        if (await targets.exists()) await targets.delete(recursive: true);
      } catch (_) {}
    });

    // The scan lists links without following them, so this entry is skipped
    // while the catalogue already holds its path and the target file exists.
    final listed = exports.listSync(followLinks: false);
    expect(listed.whereType<File>(), isEmpty);
    expect(listed.whereType<Link>().map((entry) => entry.path), [link.path]);
    c.exportedPaths = [link.path];
    c.localPathsByFileId[id] = link.path;
    await c.refreshLocalFiles();

    expect(c.exportedPaths, contains(link.path));
    expect(c.localPathsByFileId[id], link.path);
    c.files = [_entry(id, frames: 1)];

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    expect(c.hasLocalExportCopy(id), isTrue,
        reason: 'the kept path must be present in the installed snapshot');
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'the refresh already statted the kept entry for the snapshot');
  });

  test('zero-byte and directory entries at an opus path fail closed', () {
    final empty = File(p.join(exports.path, '661.opus'))
      ..writeAsBytesSync(const <int>[], flush: true);
    final dir = Directory(p.join(exports.path, '662.opus'))
      ..createSync(recursive: true);
    c.files = [_entry(661, frames: 1), _entry(662, frames: 1)];
    c.localPathsByFileId[661] = empty.path;
    c.localPathsByFileId[662] = dir.path;

    expect(c.hasLocalExportCopy(661), isFalse);
    expect(c.hasLocalExportCopy(662), isFalse);
    expect(c.hasLocalExportCopyFresh(661), isFalse);
    expect(c.hasLocalExportCopyFresh(662), isFalse);
  });
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);
