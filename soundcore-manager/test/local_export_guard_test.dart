// P0-4/P0-5: `.opus.bin` is not a playable local copy, and every local
// delete/rename entry point shares the controller-side mutation guard.

import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('local_export_guard_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  test('only a raw .opus.bin still counts as not downloaded', () async {
    const fileId = 1783919001;
    final raw = File('${directory.path}/1783919001_Raw.opus.bin')
      ..writeAsBytesSync([1, 2, 3]);
    final controller = RecorderController(loadPersistedState: false)
      ..files = [OfflineFileEntry(fileId: fileId, sizeBytes: 3)]
      ..localPathsByFileId[fileId] = raw.path
      ..selectedFileIds.add(fileId)
      ..selecting = true;
    addTearDown(controller.dispose);

    expect(controller.hasLocalExportCopy(fileId), isFalse);
    expect(controller.unexportedFiles.map((file) => file.fileId), [fileId]);
    expect(controller.selectedUnexportedFiles.map((file) => file.fileId), [
      fileId,
    ]);
  });

  for (final suffix in const ['.opus', '.wav']) {
    test('a playable $suffix local copy is excluded from unexported', () async {
      const fileId = 1783919011;
      // One list unit = one 20 ms frame. The exact rule compares a raw Opus
      // by byte length and a WAV by its header duration, so the fixture must
      // be a real one-frame copy of the manifest, not a stub.
      final copy = File('${directory.path}/1783919011_Copy$suffix')
        ..writeAsBytesSync(
          suffix == '.wav' ? wavForOpus(opusFrameBytes) : opusPayload(1),
        );
      final controller = RecorderController(loadPersistedState: false)
        ..files = [
          OfflineFileEntry(
            fileId: fileId,
            sizeBytes: OfflineFileEntry.listUnitsPerFrame,
          ),
        ]
        ..localPathsByFileId[fileId] = copy.path;
      addTearDown(controller.dispose);

      expect(controller.hasLocalExportCopy(fileId), isTrue);
      expect(controller.unexportedFiles, isEmpty);
    });
  }

  test(
    'deleteLocalExports is refused while a Wi-Fi export is active',
    () async {
      final file = File('${directory.path}/1783919021_Export.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [file.path]
        ..exportProgress = ExportProgress(
          phase: ExportPhase.transferring,
          totalFiles: 1,
        );
      addTearDown(controller.dispose);

      final result = await controller.deleteLocalExports([file.path]);

      expect(result.deleted, 0);
      expect(result.failed.single, contains('当前有导出/下载任务，请稍后重试'));
      expect(controller.errorMessage, '当前有导出/下载任务，请稍后重试');
      expect(file.existsSync(), isTrue);
      expect(controller.exportedPaths, [file.path]);
    },
  );

  test(
    'deleteLocalExports is refused while a BLE download is active',
    () async {
      final file = File('${directory.path}/1783919022_Download.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [file.path]
        ..downloadingFileId = 42;
      addTearDown(controller.dispose);

      final result = await controller.deleteLocalExports([file.path]);

      expect(result.deleted, 0);
      expect(result.failed.single, contains('当前有导出/下载任务，请稍后重试'));
      expect(file.existsSync(), isTrue);
    },
  );

  test(
    'renameLocalExport is guarded by the same local mutation check',
    () async {
      final file = File('${directory.path}/1783919023_Rename.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [file.path]
        ..downloadingFileId = 42;
      addTearDown(controller.dispose);

      await expectLater(
        controller.renameLocalExport(file.path, 'Renamed'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '当前有导出/下载任务，请稍后重试',
          ),
        ),
      );
      expect(controller.errorMessage, '当前有导出/下载任务，请稍后重试');
      expect(file.existsSync(), isTrue);
      expect(
        File('${directory.path}/1783919023_Renamed.wav').existsSync(),
        isFalse,
      );
    },
  );

  test(
    'an active auto transfer refuses both local delete and rename',
    () async {
      final file = File('${directory.path}/1783919024_Auto.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final controller = _AutoTransferController()..exportedPaths = [file.path];
      addTearDown(controller.dispose);

      final deleted = await controller.deleteLocalExports([file.path]);
      expect(deleted.deleted, 0);
      expect(deleted.failed.single, contains('当前有导出/下载任务，请稍后重试'));
      expect(controller.errorMessage, '当前有导出/下载任务，请稍后重试');

      final renamed = await controller.renameLocalExports([
        (path: file.path, label: 'Renamed'),
      ]);
      expect(renamed.renamed, 0);
      expect(renamed.failed.single.reason, '当前有导出/下载任务，请稍后重试');
      expect(file.existsSync(), isTrue);
    },
  );
}

class _AutoTransferController extends RecorderController {
  _AutoTransferController() : super(loadPersistedState: false);

  @override
  bool get autoTransferActive => true;
}
