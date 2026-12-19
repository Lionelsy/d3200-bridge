// Local export facts are read from a per-directory snapshot instead of one
// stat per row and per UI build.
//
// Every test runs inside the per-file app root and uses only the controller's
// public read entry points plus the documented testing counters/invalidation
// seam.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _testRoot;

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

RecorderController _controller() {
  final c = RecorderController(loadPersistedState: false);
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory exports;
  late RecorderController c;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_local_facts_');
    AppSettingsStore.debugFileOverride = _testRoot.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    exports = _testRoot.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    await exports.create(recursive: true);
    c = _controller();
  });

  tearDown(() async {
    final dir = exports;
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  File writeOpus(int id, int frames) {
    final file = File(p.join(exports.path, '$id.opus'));
    file.writeAsBytesSync(Uint8List(frames * opusFrameBytes), flush: true);
    return file;
  }

  test('cold read stats each row once and a warm read only stats the '
      'directory', () {
    final p1 = writeOpus(101, 1).path;
    final p2 = writeOpus(102, 2).path;
    c.files = [_entry(101, frames: 1), _entry(102, frames: 2)];
    c.localPathsByFileId[101] = p1;
    c.localPathsByFileId[102] = p2;

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 2);
    expect(c.localFileFactsProbeCountForTesting - probe0, 2);

    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir1, 1,
        reason: 'the directory stat runs once per read entry');
    expect(c.localFileStatCountForTesting - file1, 0,
        reason: 'warm rows reuse the snapshot entries');
    expect(c.localFileFactsProbeCountForTesting - probe1, 2);
  });

  test('a present but non-exact candidate does at most one verification stat '
      'and does not change probe counting', () {
    final path = File(p.join(exports.path, '103.opus'))
      ..writeAsBytesSync(Uint8List(159), flush: true);
    c.files = [_entry(103, frames: 1)];
    c.localPathsByFileId[103] = path.path;
    expect(c.hasLocalExportCopy(103), isFalse);

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(103), isFalse);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 1,
        reason: 'one verification stat for the inexact candidate');
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);
  });

  test('a missing candidate never stats a file', () {
    c.files = [_entry(104, frames: 1)];
    c.localPathsByFileId[104] = p.join(exports.path, '104.opus');
    expect(c.hasLocalExportCopy(104), isFalse);

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(104), isFalse);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0);
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);
  });

  test('refreshLocalFiles installs the snapshot before the first build', () async {
    writeOpus(201, 1);
    writeOpus(202, 2);
    await c.refreshLocalFiles();
    c.files = [_entry(201, frames: 1), _entry(202, frames: 2)];
    // The catalogue prefers the files the refresh just loaded.
    c.localPathsByFileId[201] = p.join(exports.path, '201.opus');
    c.localPathsByFileId[202] = p.join(exports.path, '202.opus');

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'the load already installed the directory snapshot');
  });

  test('refreshLocalFiles drops a registered path whose file is missing',
      () async {
    final missing = p.join(exports.path, '203.opus');
    c.exportedPaths = [missing];
    c.localPathsByFileId[203] = missing;
    await c.refreshLocalFiles();
    expect(c.exportedPaths, isNot(contains(missing)));
    expect(c.localPathsByFileId, isNot(contains(203)));

    c.files = [_entry(203, frames: 1)];
    final file0 = c.localFileStatCountForTesting;
    expect(c.hasLocalExportCopy(203), isFalse);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'a missing kept candidate never falls back to a per-file stat');
  });

  test('external create, delete and rename are seen on the next read', () async {
    final file = writeOpus(301, 1);
    c.files = [_entry(301, frames: 1)];
    c.localPathsByFileId[301] = file.path;
    expect(c.hasLocalExportCopy(301), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    file.deleteSync();
    expect(c.hasLocalExportCopy(301), isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    File(file.path).writeAsBytesSync(
      Uint8List(opusFrameBytes),
      flush: true,
    );
    expect(c.hasLocalExportCopy(301), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    final renamed = File(file.path)
        .renameSync(p.join(exports.path, '301_renamed.opus'))
        .path;
    expect(c.hasLocalExportCopy(301), isFalse);

    c.localPathsByFileId[301] = renamed;
    expect(c.hasLocalExportCopy(301), isTrue);
  });

  test('a missing directory fails closed without per-row file stats', () {
    final missingDir = p.join(_testRoot.root.path, 'no-such-exports');
    c.files = [_entry(401, frames: 1), _entry(402, frames: 1)];
    c.localPathsByFileId[401] = p.join(missingDir, '401.opus');
    c.localPathsByFileId[402] = p.join(missingDir, '402.opus');

    final file0 = c.localFileStatCountForTesting;
    expect(c.unexportedFiles.map((entry) => entry.fileId), [401, 402]);
    expect(c.localFileStatCountForTesting - file0, 0);
  });

  test('same-length WAV rewrite is recognized after explicit invalidation',
      () async {
    final valid = wavForOpus(opusFrameBytes);
    final file = File(p.join(exports.path, '501.wav'));
    final modified = DateTime(2026, 1, 1, 12);
    file
      ..writeAsBytesSync(valid, flush: true)
      ..setLastModifiedSync(modified);
    c.files = [_entry(501, frames: 1)];
    c.localPathsByFileId[501] = file.path;
    expect(c.hasLocalExportCopy(501), isTrue);

    // Same byte length and same file mtime; only the byte rate in the WAV
    // header changes, so the duration no longer matches the manifest.
    final altered = Uint8List.fromList(valid);
    final data = ByteData.sublistView(altered);
    data.setUint32(28, 48000, Endian.little);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    file
      ..writeAsBytesSync(altered, flush: true)
      ..setLastModifiedSync(modified);

    c.invalidateLocalFileFactsForTesting();
    expect(c.hasLocalExportCopy(501), isFalse);
  });

  test('warm WAV rows reuse the snapshot without per-row file stats', () {
    final file = File(p.join(exports.path, '502.wav'))
      ..writeAsBytesSync(wavForOpus(opusFrameBytes), flush: true);
    c.files = [_entry(502, frames: 1)];
    c.localPathsByFileId[502] = file.path;

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 1,
        reason: 'the cold directory snapshot stats each entry once');
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);

    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 0,
        reason: 'an exact WAV row must not stat the file on warm builds');
    expect(c.localFileFactsProbeCountForTesting - probe1, 1);
  });
}
