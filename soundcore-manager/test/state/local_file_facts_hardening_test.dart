// Cache-invalidation boundaries for the local export disk-facts cache.
//
// The adversarial suite covers warm reads and the fresh path. These cases pin
// the two remaining boundaries:
//   * an in-place truncation is caught by the verification stat and updates the
//     directory snapshot so the next read takes the cached zero-length reject
//     without touching the file again;
//   * a WAV header is trusted for less than two seconds: at 1999 ms the cached
//     facts answer the read with zero file stats, at 2000 ms the header is
//     re-read and a same-size/same-mtime rewrite is rejected.
//
// All times come from the injected monotonic test clock; no sleep or wall-clock
// assertion is involved. Files and the settings root live in a private temp
// directory.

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

  setUpAll(() async {
    _root = await installAppTestRoot('anker_local_facts_hardening_');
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
  });

  tearDown(() async {
    if (await exports.exists()) await exports.delete(recursive: true);
  });

  test('an in-place truncation invalidates the snapshot and a second read '
      'rejects the cached zero-length entry without a file stat', () async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    const id = 681;
    final file = File(p.join(exports.path, '$id.opus'));
    file.writeAsBytesSync(
      Uint8List(2 * opusFrameBytes),
      flush: true,
    );
    c.files = [_entry(id, frames: 2)];
    c.localPathsByFileId[id] = file.path;
    expect(
      c.hasLocalExportCopy(id),
      isTrue,
      reason: 'the 2-frame file warms the directory snapshot at 320 bytes',
    );

    // Truncate the file in place (no directory entry change) and expect the
    // three-frame manifest so the cached 320 B facts no longer match.
    file.writeAsBytesSync(const <int>[], flush: true);
    expect(file.lengthSync(), 0);
    c.files = [_entry(id, frames: 3)];

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(
      c.hasLocalExportCopy(id),
      isFalse,
      reason: 'the verification stat sees the zero-length file',
    );
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);
    expect(
      c.localFileStatCountForTesting - file0,
      1,
      reason: 'the inexact cached candidate is verified with one stat',
    );
    expect(
      c.localDirStatCountForTesting - dir0,
      1,
      reason: 'each read entry refreshes the directory snapshot once',
    );

    // The verification updated the directory snapshot to zero bytes, so the
    // next read rejects the entry from the snapshot without a file stat.
    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(c.localFileFactsProbeCountForTesting - probe1, 1);
    expect(
      c.localFileStatCountForTesting - file1,
      0,
      reason: 'the zero-length snapshot entry fails closed before any stat',
    );
    expect(c.localDirStatCountForTesting - dir1, 1);
  });

  test('a cached WAV header expires at the two second boundary', () async {
    const id = 691;
    final wav = File(p.join(exports.path, '$id.wav'));
    final valid = wavForOpus(opusFrameBytes);
    final modified = DateTime(2026, 1, 1, 12);
    wav
      ..writeAsBytesSync(valid, flush: true)
      ..setLastModifiedSync(modified);

    var now = DateTime(2026, 6, 1, 12, 0, 0);
    final c = RecorderController(
      loadPersistedState: false,
      clock: () => now,
    );
    addTearDown(c.dispose);
    c.files = [_entry(id, frames: 1)];
    c.localPathsByFileId[id] = wav.path;
    expect(c.hasLocalExportCopy(id), isTrue);

    // Rewrite the header's byte rate in place, keeping the byte length and the
    // mtime identical so only the header TTL can detect the change.
    final altered = Uint8List.fromList(valid);
    ByteData.sublistView(altered).setUint32(28, 48000, Endian.little);
    wav
      ..writeAsBytesSync(altered, flush: true)
      ..setLastModifiedSync(modified);

    now = now.add(const Duration(milliseconds: 1999));
    final file0 = c.localFileStatCountForTesting;
    expect(
      c.hasLocalExportCopy(id),
      isTrue,
      reason: '1999 ms is inside the cached header lifetime',
    );
    expect(
      c.localFileStatCountForTesting - file0,
      0,
      reason: 'a cached header hit performs no per-file stat',
    );

    now = now.add(const Duration(milliseconds: 1));
    final file1 = c.localFileStatCountForTesting;
    expect(
      c.hasLocalExportCopy(id),
      isFalse,
      reason: 'at 2000 ms the header is re-read and the rewrite is rejected',
    );
    expect(
      c.localFileStatCountForTesting - file1,
      1,
      reason: 'the expired cache falls through to one verification stat',
    );
  });
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);
