// P0-6 / Phase 2B1: batch local rename is serial, skips conflicts, keeps the
// id prefix + suffix, migrates metadata for successes, leaves failures alone,
// and persists the transcript store once at the end.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('batch_rename_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    controller = RecorderController(loadPersistedState: false);
  });

  tearDown(() async {
    controller.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  File export(String name, String bytes) =>
      File(p.join(directory.path, name))..writeAsStringSync(bytes);

  /// A real 44-byte-header PCM WAV so [RecorderController.localDurationForPath]
  /// reads a non-zero duration from the file itself.
  File wavExport(String name, int seconds) {
    const byteRate = 48000 * 2;
    final dataLength = byteRate * seconds;
    final bytes = Uint8List(44 + dataLength);
    final header = ByteData.sublistView(bytes);
    bytes.setAll(0, 'RIFF'.codeUnits);
    bytes.setAll(8, 'WAVE'.codeUnits);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint32(40, dataLength, Endian.little);
    return File(p.join(directory.path, name))..writeAsBytesSync(bytes);
  }

  /// [localDurationForPath] returns null while the async read is in flight;
  /// poll until the cache is seeded.
  Future<Duration?> loadedDuration(String path) async {
    for (var attempt = 0; attempt < 500; attempt++) {
      final value = controller.localDurationForPath(path);
      if (value != null) return value;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return controller.localDurationForPath(path);
  }

  test(
    '3 items with 1 conflict: 2 rename, 1 keeps its original path',
    () async {
      final first = export('1783918001_Alpha.wav', 'alpha');
      final second = export('1783918002_Beta.wav', 'beta');
      final third = export('1783918003_Gamma.wav', 'gamma');
      final conflict = export('1783918003_Taken.wav', 'existing');
      controller
        ..exportedPaths = [first.path, second.path, third.path]
        ..transcriptsByPath[first.path] = 'alpha transcript'
        ..transcriptsByPath[third.path] = 'gamma transcript'
        ..speakerAliasesByPath[second.path] = {'1': '张三'}
        ..expandedLocalPath = second.path;

      final outcome = await controller.renameLocalExports([
        (path: first.path, label: 'Alpha 2'),
        (path: second.path, label: 'Beta 2'),
        (path: third.path, label: 'Taken'),
      ]);

      final firstNew = p.join(directory.path, '1783918001_Alpha 2.wav');
      final secondNew = p.join(directory.path, '1783918002_Beta 2.wav');
      expect(outcome.renamed, 2);
      expect(outcome.unchanged, 0);
      expect(outcome.failed, hasLength(1));
      expect(outcome.failed.single.path, third.path);
      expect(outcome.failed.single.label, 'Taken');
      expect(outcome.failed.single.reason, '同名文件已存在');
      expect(outcome.newPaths, [firstNew, secondNew]);

      expect(File(firstNew).readAsStringSync(), 'alpha');
      expect(File(secondNew).readAsStringSync(), 'beta');
      expect(
        third.readAsStringSync(),
        'gamma',
        reason: 'failed item is intact',
      );
      expect(conflict.readAsStringSync(), 'existing');

      // Successes moved their metadata; the failed item keeps its old keys.
      expect(controller.transcriptsByPath[firstNew], 'alpha transcript');
      expect(controller.transcriptsByPath.containsKey(first.path), isFalse);
      expect(controller.transcriptsByPath[third.path], 'gamma transcript');
      expect(controller.speakerAliasesByPath[secondNew], {'1': '张三'});
      expect(controller.expandedLocalPath, secondNew);
      expect(controller.localPathFor(1783918001), firstNew);
      expect(controller.localPathFor(1783918002), secondNew);
      expect(controller.localPathFor(1783918003), third.path);
      expect(controller.errorMessage, contains('同名文件已存在'));

      // The final single persist contains every successful new path and the
      // failed item's unchanged path.
      final persisted = File(
        p.join(directory.path, 'AnkerRecorder', 'transcripts.json'),
      ).readAsStringSync();
      expect(persisted, contains(firstNew));
      expect(persisted, contains(third.path));
      expect(persisted, isNot(contains(first.path)));
    },
  );

  test(
    'an unchanged label counts as unchanged, not as a rename/failure',
    () async {
      final first = export('1783918011_Alpha.wav', 'alpha');
      final second = export('1783918012_Beta.wav', 'beta');
      controller.exportedPaths = [first.path, second.path];

      final outcome = await controller.renameLocalExports([
        (path: first.path, label: '  Alpha  '),
        (path: second.path, label: 'Beta 2'),
      ]);

      expect(outcome.renamed, 1);
      expect(outcome.unchanged, 1);
      expect(outcome.failed, isEmpty);
      expect(outcome.newPaths, [
        p.join(directory.path, '1783918012_Beta 2.wav'),
      ]);
      expect(first.readAsStringSync(), 'alpha');
      expect(File(outcome.newPaths.single).readAsStringSync(), 'beta');
    },
  );

  test('id prefix and .wav/.opus/.opus.bin suffixes are preserved', () async {
    final wav = export('1783918021_One.wav', 'wav');
    final opus = export('1783918022_Two.opus', 'opus');
    final raw = export('1783918023_Three.opus.bin', 'raw');
    controller.exportedPaths = [wav.path, opus.path, raw.path];

    final outcome = await controller.renameLocalExports([
      (path: wav.path, label: 'New'),
      (path: opus.path, label: 'New'),
      (path: raw.path, label: 'New'),
    ]);

    expect(outcome.renamed, 3);
    expect(outcome.failed, isEmpty);
    expect(outcome.newPaths.map(p.basename), [
      '1783918021_New.wav',
      '1783918022_New.opus',
      '1783918023_New.opus.bin',
    ]);
    expect(outcome.newPaths.map(ExportCatalog.fileIdFromPath), [
      1783918021,
      1783918022,
      1783918023,
    ]);
    expect(File(outcome.newPaths[2]).readAsStringSync(), 'raw');
  });

  test(
    'the batch guard refuses export/download work before any rename',
    () async {
      final first = export('1783918031_Alpha.wav', 'alpha');
      final second = export('1783918032_Beta.wav', 'beta');
      controller
        ..exportedPaths = [first.path, second.path]
        ..downloadingFileId = 999;

      final outcome = await controller.renameLocalExports([
        (path: first.path, label: 'Alpha 2'),
        (path: second.path, label: 'Beta 2'),
      ]);

      expect(outcome.renamed, 0);
      expect(outcome.unchanged, 0);
      expect(outcome.newPaths, isEmpty);
      expect(outcome.failed, hasLength(2));
      expect(
        outcome.failed.map((item) => item.reason),
        everyElement('当前有导出/下载任务，请稍后重试'),
      );
      expect(controller.errorMessage, '当前有导出/下载任务，请稍后重试');
      expect(first.readAsStringSync(), 'alpha');
      expect(second.readAsStringSync(), 'beta');
      expect(
        File(p.join(directory.path, '1783918031_Alpha 2.wav')).existsSync(),
        isFalse,
      );
    },
  );

  test('playback stops once up front when a batch item is loaded', () async {
    final counting = _CountingStopController();
    addTearDown(counting.dispose);
    final first = export('1783918041_Alpha.wav', 'alpha');
    final second = export('1783918042_Beta.wav', 'beta');
    counting
      ..exportedPaths = [first.path, second.path]
      ..playingPath = first.path
      ..playingFileId = 1783918041
      ..isPlaying = true;

    final outcome = await counting.renameLocalExports([
      (path: first.path, label: 'Alpha 2'),
      (path: second.path, label: 'Beta 2'),
    ]);

    expect(counting.stopCalls, 1);
    expect(counting.playingPath, isNull);
    expect(
      outcome.renamed,
      2,
      reason: 'stopping playback must not fail a rename',
    );
  });

  test(
    'the per-item guard blocks only the item it sees and resumes afterwards',
    () async {
      final first = export('1783918061_Alpha.wav', 'alpha');
      final second = export('1783918062_Beta.wav', 'beta');
      final third = export('1783918063_Gamma.wav', 'gamma');
      controller.exportedPaths = [first.path, second.path, third.path];

      // Start a BLE download right before item 2 is checked, and finish it
      // before item 3: the guard must be re-read for every item.
      final progress = <(int, int)>[];
      final outcome = await controller.renameLocalExports(
        [
          (path: first.path, label: 'Alpha 2'),
          (path: second.path, label: 'Beta 2'),
          (path: third.path, label: 'Gamma 2'),
        ],
        onProgress: (done, total) {
          progress.add((done, total));
          if (done == 1) controller.downloadingFileId = 999;
          if (done == 2) controller.downloadingFileId = null;
        },
      );

      expect(outcome.renamed, 2);
      expect(outcome.unchanged, 0);
      expect(outcome.failed, hasLength(1));
      expect(outcome.failed.single.path, second.path);
      expect(outcome.failed.single.label, 'Beta 2');
      expect(outcome.failed.single.reason, '当前有导出/下载任务，请稍后重试');
      expect(progress, [(1, 3), (2, 3), (3, 3)]);

      // Item 1 and item 3 were renamed around the blocked item.
      expect(
        File(
          p.join(directory.path, '1783918061_Alpha 2.wav'),
        ).readAsStringSync(),
        'alpha',
      );
      expect(
        File(
          p.join(directory.path, '1783918063_Gamma 2.wav'),
        ).readAsStringSync(),
        'gamma',
      );
      // Item 2 was never touched.
      expect(second.readAsStringSync(), 'beta');
      expect(
        File(p.join(directory.path, '1783918062_Beta 2.wav')).existsSync(),
        isFalse,
      );
      expect(controller.errorMessage, contains('当前有导出/下载任务，请稍后重试'));
    },
  );

  test('a renamed WAV keeps its cached duration under the new path', () async {
    final source = wavExport('1783918071_Alpha.wav', 2);
    controller.exportedPaths = [source.path];

    expect(await loadedDuration(source.path), const Duration(seconds: 2));

    final outcome = await controller.renameLocalExports([
      (path: source.path, label: 'Alpha 2'),
    ]);
    final newPath = p.join(directory.path, '1783918071_Alpha 2.wav');
    expect(outcome.renamed, 1);
    expect(outcome.newPaths, [newPath]);

    expect(
      controller.localDurationForPath(newPath),
      const Duration(seconds: 2),
      reason: 'the cached duration must move with the file',
    );
    expect(
      controller.localDurationForPath(source.path),
      isNull,
      reason: 'the old path must not keep serving a stale duration',
    );
    expect(File(source.path).existsSync(), isFalse);
    expect(File(newPath).existsSync(), isTrue);
  });

  test('onProgress reports every item of the serial batch', () async {
    final first = export('1783918051_Alpha.wav', 'alpha');
    final second = export('1783918052_Beta.wav', 'beta');
    final third = export('1783918053_Gamma.wav', 'gamma');
    export('1783918053_Taken.wav', 'existing');
    controller.exportedPaths = [first.path, second.path, third.path];

    final progress = <(int, int)>[];
    final outcome = await controller.renameLocalExports([
      (path: first.path, label: 'Alpha 2'),
      (path: second.path, label: 'Beta'),
      (path: third.path, label: 'Taken'),
    ], onProgress: (done, total) => progress.add((done, total)));

    expect(progress, [(1, 3), (2, 3), (3, 3)]);
    expect(outcome.renamed, 1);
    expect(outcome.unchanged, 1);
    expect(outcome.failed, hasLength(1));
  });
}

class _CountingStopController extends RecorderController {
  _CountingStopController() : super(loadPersistedState: false);

  int stopCalls = 0;

  @override
  Future<void> stopPlayback() async {
    stopCalls++;
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
  }
}
