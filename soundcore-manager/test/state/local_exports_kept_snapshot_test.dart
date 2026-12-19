// Paths kept by a local export scan must be installed into the directory
// snapshot.
//
// A live stream or a WAV conversion can register a file after the directory
// enumeration finished. The scan keeps that path while the file still exists,
// so later local-fact queries must resolve it from the installed snapshot
// without reporting it missing or statting it per row.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory exports;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_local_kept_snapshot_');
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

  test('a live-stream path registered during the scan is kept in the '
      'snapshot and resolves on the first read', () async {
    const scannedId = 700;
    const keptId = 701;
    const scannedFrames = 1;
    const keptFrames = 3;
    const keptBytes = keptFrames * opusFrameBytes;
    final scannedPath = p.join(exports.path, '$scannedId.opus');
    final keptPath = p.join(exports.path, '$keptId.opus');
    File(scannedPath).writeAsBytesSync(
      Uint8List(scannedFrames * opusFrameBytes),
      flush: true,
    );
    var hookCalls = 0;
    late final RecorderController c;
    c = RecorderController(
      loadPersistedState: false,
      localExportScanHook: () async {
        hookCalls++;
        await File(keptPath).writeAsBytes(Uint8List(keptBytes), flush: true);
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: true,
            fileId: keptId,
            path: keptPath,
            bytesReceived: keptBytes,
          ),
        );
      },
    );
    addTearDown(c.dispose);

    await c.refreshLocalFiles();

    expect(hookCalls, 1);
    expect(c.exportedPaths, containsAll(<String>[scannedPath, keptPath]));
    expect(c.localPathsByFileId[scannedId], scannedPath);
    expect(c.localPathsByFileId[keptId], keptPath);
    c.files = [
      _entry(scannedId, frames: scannedFrames),
      _entry(keptId, frames: keptFrames),
    ];

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(keptId), isTrue,
        reason: 'the kept path must be present in the installed snapshot');
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'the refresh already statted the kept path for the snapshot');
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);

    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    final probe1 = c.localFileFactsProbeCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 0,
        reason: 'repeated reads reuse the snapshot entry');
    expect(c.localFileFactsProbeCountForTesting - probe1, 2);
  });

  test('a WAV conversion path registered during the scan is kept in the '
      'snapshot and resolves on the first read', () async {
    const id = 702;
    const frames = 2;
    const opusBytes = frames * opusFrameBytes;
    final opusPath = p.join(exports.path, '$id.opus');
    final wavPath = p.join(exports.path, '$id.wav');
    var hookCalls = 0;
    String? convertedPath;
    late final RecorderController c;
    c = RecorderController(
      loadPersistedState: false,
      wavConverter: (source) async {
        expect(source, opusPath);
        await File(wavPath).writeAsBytes(wavForOpus(opusBytes), flush: true);
        return wavPath;
      },
      localExportScanHook: () async {
        hookCalls++;
        convertedPath = await c.debugConvertExportToWav(
          opusPath,
          register: true,
        );
      },
    );
    addTearDown(c.dispose);

    await c.refreshLocalFiles();

    expect(hookCalls, 1);
    expect(convertedPath, wavPath);
    expect(File(opusPath).existsSync(), isFalse,
        reason: 'only the registered WAV exists; the raw source is absent');
    expect(File(wavPath).existsSync(), isTrue);
    expect(c.exportedPaths, contains(wavPath));
    expect(c.localPathsByFileId[id], wavPath);
    c.files = [_entry(id, frames: frames)];

    final dir0 = c.localDirStatCountForTesting;
    final file0 = c.localFileStatCountForTesting;
    final probe0 = c.localFileFactsProbeCountForTesting;
    expect(c.hasLocalExportCopy(id), isTrue,
        reason: 'the kept WAV must be present in the installed snapshot');
    expect(c.localDirStatCountForTesting - dir0, 1);
    expect(c.localFileStatCountForTesting - file0, 0,
        reason: 'the refresh already statted the kept WAV for the snapshot');
    expect(c.localFileFactsProbeCountForTesting - probe0, 1);

    final dir1 = c.localDirStatCountForTesting;
    final file1 = c.localFileStatCountForTesting;
    expect(c.unexportedFiles, isEmpty);
    expect(c.localDirStatCountForTesting - dir1, 1);
    expect(c.localFileStatCountForTesting - file1, 0,
        reason: 'repeated reads reuse the snapshot entry');
  });

  test('a kept path in the snapshot still reports external delete, '
      'recreation and rename', () async {
    const id = 703;
    const frames = 1;
    const bytes = frames * opusFrameBytes;
    final opusPath = p.join(exports.path, '$id.opus');
    late final RecorderController c;
    c = RecorderController(
      loadPersistedState: false,
      localExportScanHook: () async {
        await File(opusPath).writeAsBytes(Uint8List(bytes), flush: true);
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: true,
            fileId: id,
            path: opusPath,
            bytesReceived: bytes,
          ),
        );
      },
    );
    addTearDown(c.dispose);
    await c.refreshLocalFiles();
    c.files = [_entry(id, frames: frames)];
    expect(c.hasLocalExportCopy(id), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    File(opusPath).deleteSync();
    expect(c.hasLocalExportCopy(id), isFalse,
        reason: 'an externally deleted kept file must not stay in the snapshot');
    expect(c.unexportedFiles.map((entry) => entry.fileId), [id]);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    File(opusPath).writeAsBytesSync(Uint8List(bytes), flush: true);
    expect(c.hasLocalExportCopy(id), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    final renamed = File(opusPath)
        .renameSync(p.join(exports.path, '${id}_moved.opus'))
        .path;
    expect(c.hasLocalExportCopy(id), isFalse);
    c.localPathsByFileId[id] = renamed;
    expect(c.hasLocalExportCopy(id), isTrue);
  });
}
