import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Ble ble;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-download-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _Ble();
    controller = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..encryptReady = true
      // Keep this suite on the historical "pull tries a derived WAV" world;
      // the default-off policy has its own cases at the end of the file.
      ..autoGenerateWav = true
      ..phase = AppPhase.ready;
  });

  tearDown(() async {
    controller.autoRealtime = false;
    ble.finish();
    await _until(
      () =>
          !controller.autoTransferActive &&
          controller.downloadingFileId == null,
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await directory.delete(recursive: true);
  });

  Future<void> startBacklog() async {
    final exports = await Directory('${directory.path}/AnkerRecorder/exports')
        .create(recursive: true);
    // The list reports 20 units per frame and the catalogue's completeness
    // check is exact for raw Opus (one 160 B frame per unit), so an existing
    // 160 B .opus is a completed recording and is not queued again.
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(160, 0));
    await controller.listFiles();
    ble.filePage([103, 102, 101]);
    await _until(() => ble.downloads.isNotEmpty);
    expect(ble.downloads.first, 103);
  }

  test(
    'auto transfer counts completed device recordings, not batch attempts',
    () async {
      await startBacklog();
      expect(controller.statusMessage, startsWith('自动传输 1/3'));
      ble.finish();
      await _until(() => ble.downloads.length == 2);
      expect(controller.statusMessage, startsWith('自动传输 2/3'));
    },
  );

  test('manual download takes priority over a running BLE backlog', () async {
    await startBacklog();
    final requested = controller.files.singleWhere((f) => f.fileId == 102);
    final work = controller.downloadFileOverBle(requested);
    expect(controller.downloadingFileId, 102);
    await _until(() => ble.downloads.contains(102));
    ble.finish();
    await work;
    expect(controller.localPathFor(102), isNotNull);
    expect(controller.downloadingFileId, isNull);
    await _until(() => ble.downloads.length == 3);
    expect(ble.downloads, [103, 102, 103]);
  });

  test(
    'failed automatic downloads do not increment the completed count',
    () async {
      ble.failDownloads.add(103);
      await startBacklog();
      await _until(() => ble.downloads.length == 2);
      expect(controller.statusMessage, startsWith('自动传输 1/3'));
      expect(controller.localPathFor(103), isNull);
    },
  );

  test(
    'manual request during backlog preparation reserves the BLE puller',
    () async {
      Future<void>? manual;
      void request() {
        if (!controller.autoTransferActive || manual != null) return;
        controller.removeListener(request);
        manual = controller.downloadFileOverBle(
          controller.files.singleWhere((file) => file.fileId == 102),
        );
      }

      controller.addListener(request);
      await controller.listFiles();
      ble.filePage([103, 102]);
      await _until(() => ble.downloads.isNotEmpty);
      expect(ble.downloads, [102]);
      expect(controller.downloadingFileId, 102);
      ble.finish();
      await manual;
      await _until(() => ble.downloads.length == 2);
      expect(ble.downloads, [102, 103]);
    },
  );

  test('a truncated local export is downloaded again', () async {
    final exports = await Directory('${directory.path}/AnkerRecorder/exports')
        .create(recursive: true);
    // One 20 ms frame on disk; the device lists 8 frames (160 ms).
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(160, 0));
    await controller.listFiles();
    ble.filePage([101], listSize: 160);
    await _until(() => ble.downloads.isNotEmpty);
    expect(ble.downloads, [101]);
  });

  test('a complete local export is not downloaded again', () async {
    final exports = await Directory('${directory.path}/AnkerRecorder/exports')
        .create(recursive: true);
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(1280, 0));
    await controller.listFiles();
    ble.filePage([101], listSize: 160);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(ble.downloads, isEmpty);
  });

  test('refused file list reports an error and keeps the known list', () async {
    controller.autoRealtime = false;
    await controller.listFiles();
    ble.filePage([103, 102]);
    await _until(() => controller.files.length == 2);

    await controller.listFiles();
    ble.refuseFileList();
    await _until(() => controller.errorMessage != null);

    expect(controller.files.map((f) => f.fileId), [103, 102]);
  });

  Future<void> loadMissingFiles(List<int> ids) async {
    // Disable the background pass: it would otherwise own the transport and
    // the batch guard would (correctly) refuse to start.
    controller.autoRealtime = false;
    await controller.listFiles();
    ble.filePage(ids);
    await _until(() => controller.files.length == ids.length);
  }

  test('batch downloads two missing files serially in input order', () async {
    await loadMissingFiles([102, 101]);
    final work = controller.downloadFilesOverBle([102, 101]);

    await _until(() => ble.downloads.length == 1);
    expect(controller.batchProgress?.index, 1);
    expect(controller.batchProgress?.total, 2);
    expect(controller.batchProgress?.canCancel, isTrue);
    ble.finish();

    await _until(() => ble.downloads.length == 2);
    expect(controller.batchProgress?.index, 2);
    ble.finish();

    final outcome = await work;
    expect(ble.downloads, [102, 101]);
    expect(outcome.downloaded, 2);
    expect(outcome.skipped, 0);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingIds, isEmpty);
    expect(outcome.cancelled, isFalse);
    expect(controller.localPathFor(102), isNotNull);
    expect(controller.localPathFor(101), isNotNull);
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);
  });

  test('cancel after the first item never pulls the second', () async {
    await loadMissingFiles([102, 101]);
    void stopAtSecond() {
      if (controller.batchProgress?.index == 2) {
        // Run after this notification returns; a reentrant notify from inside
        // a listener would be harder to reason about.
        Future<void>.microtask(controller.cancelBleBatchDownload);
      }
    }

    controller.addListener(stopAtSecond);
    addTearDown(() => controller.removeListener(stopAtSecond));

    final work = controller.downloadFilesOverBle([102, 101]);
    await _until(() => ble.downloads.length == 1);
    ble.finish();

    final outcome = await work;
    expect(ble.downloads, [102]);
    expect(outcome.downloaded, 1);
    expect(outcome.remainingIds, [101]);
    expect(outcome.cancelled, isTrue);
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);
  });

  test('a live/locked id refuses the whole batch before any pull', () async {
    await loadMissingFiles([102, 101]);
    controller.recording = true;
    controller.realtimeState = const RealtimeStreamState(
      active: true,
      fileId: 102,
    );

    final outcome = await controller.downloadFilesOverBle([102, 101]);
    expect(ble.downloads, isEmpty);
    expect(outcome.downloaded, 0);
    expect(outcome.remainingIds, [102, 101]);
    expect(outcome.failed.map((failure) => failure.fileId), [102, 101]);
    expect(controller.errorMessage, '录音保存后再下载');
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);

    controller.recording = false;
    controller.realtimeState = const RealtimeStreamState();
  });

  test('unknown take refuses the whole batch before any pull', () async {
    final flaggedBle = _Ble();
    final flagged = _FlagsController(ble: flaggedBle, unknownTake: true)
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..files = [OfflineFileEntry(fileId: 102, sizeBytes: 20)];
    addTearDown(flagged.dispose);

    final outcome = await flagged.downloadFilesOverBle([102]);
    expect(flaggedBle.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(flagged.errorMessage, '录音状态待确认，请先结束录音');
    expect(flagged.batchProgress, isNull);
  });

  test('an active auto transfer refuses the whole batch', () async {
    final flaggedBle = _Ble();
    final flagged = _FlagsController(ble: flaggedBle, autoTransfer: true)
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..files = [OfflineFileEntry(fileId: 102, sizeBytes: 20)];
    addTearDown(flagged.dispose);

    final outcome = await flagged.downloadFilesOverBle([102]);
    expect(flaggedBle.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(flagged.errorMessage, '当前传输结束后再下载');
    expect(flagged.batchProgress, isNull);
  });

  test('a complete local copy is skipped and never pulled', () async {
    final exports = await Directory('${directory.path}/AnkerRecorder/exports')
        .create(recursive: true);
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(160, 0));
    controller.autoRealtime = false;
    await controller.listFiles();
    ble.filePage([101]);
    await _until(() => controller.files.length == 1);

    final outcome = await controller.downloadFilesOverBle([101]);
    expect(outcome.downloaded, 0);
    expect(outcome.skipped, 1);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingIds, isEmpty);
    expect(ble.downloads, isEmpty);
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);
  });

  test('a failed item does not stop the rest of the batch', () async {
    await loadMissingFiles([102, 101]);
    ble.failDownloads.add(102);

    final work = controller.downloadFilesOverBle([102, 101]);
    // Both items are attempted: a non-disconnect failure is per-item.
    await _until(() => ble.downloads.length == 2);
    ble.finish();

    final outcome = await work;
    expect(outcome.downloaded, 1);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.fileId, 102);
    expect(outcome.failed.single.reason, '下载失败');
    expect(outcome.remainingIds, [102]);
    expect(controller.localPathFor(101), isNotNull);
    expect(controller.localPathFor(102), isNull);
  });

  test('disconnect after the first item stops the batch', () async {
    await loadMissingFiles([102, 101]);
    void dropAtSecond() {
      if (controller.batchProgress?.index == 2) {
        ble.connectedFlag = false;
      }
    }

    controller.addListener(dropAtSecond);
    addTearDown(() => controller.removeListener(dropAtSecond));

    final work = controller.downloadFilesOverBle([102, 101]);
    await _until(() => ble.downloads.length == 1);
    ble.finish();

    final outcome = await work;
    expect(ble.downloads, [102]);
    expect(outcome.downloaded, 1);
    expect(outcome.remainingIds, [101]);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.fileId, 101);
    expect(outcome.failed.single.reason, '连接中断');
    expect(outcome.cancelled, isFalse);
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);
  });

  test('a second batch is refused while the first pull runs', () async {
    await loadMissingFiles([102, 101]);
    final first = controller.downloadFilesOverBle([102]);
    await _until(() => ble.downloads.length == 1);

    final second = await controller.downloadFilesOverBle([101]);
    expect(second.downloaded, 0);
    expect(second.remainingIds, [101]);
    expect(controller.errorMessage, '当前传输结束后再下载');
    expect(ble.downloads, [102], reason: 'no parallel pull');

    ble.finish();
    final outcome = await first;
    expect(outcome.downloaded, 1);
    expect(controller.downloadingFileId, isNull);
  });

  test('the reservation publishes busy before the first await and closes '
      'delete/export/refresh', () async {
    await loadMissingFiles([102, 101]);
    final writesBefore = ble.writes.length;

    final work = controller.downloadFilesOverBle([102, 101]);
    // The method is synchronous up to its first await: the link owner must
    // already be visible, not only from the first item's notification.
    expect(controller.bleBatchDownloadActive, isTrue);
    expect(controller.phase, AppPhase.busy);
    expect(controller.statusMessage, '正在准备批量下载…');

    // A second batch cannot queue behind the preparation.
    final second = await controller.downloadFilesOverBle([101]);
    expect(second.remainingIds, [101]);
    expect(second.downloaded, 0);

    // Neither delete path may write 1A/10 while the batch owns the link.
    final single = await controller.deleteDeviceFileConfirmed(102);
    expect(single.failure, DeviceDeleteFailure.busy);
    final batch = await controller.deleteDeviceFilesConfirmed([101]);
    expect(batch.deleted, 0);
    expect(
      batch.results.map((result) => result.failure),
      everyElement(DeviceDeleteFailure.busy),
    );

    // A SoftAP open would disconnect BLE mid-pull.
    final endpoint = await controller.beginWifiExport();
    expect(endpoint, isNull);
    expect(controller.errorMessage, '批量下载进行中，请稍后再导出');

    // A new list generation cannot interleave with the serial pulls.
    await controller.refreshDeviceFiles();

    final newWrites = ble.writes.sublist(writesBefore);
    expect(
      newWrites.where((frame) => frame[5] == 0x1A && frame[6] == 0x10),
      isEmpty,
      reason: 'no 1A/10 delete during the batch',
    );
    expect(
      newWrites.where((frame) => frame[5] == 0x1B && frame[6] == 0x0E),
      isEmpty,
      reason: 'no 1B/0E list request during the batch',
    );

    await _until(() => ble.downloads.length == 1);
    ble.finish();
    await _until(() => ble.downloads.length == 2);
    ble.finish();

    final outcome = await work;
    expect(ble.downloads, [102, 101]);
    expect(outcome.downloaded, 2);
    expect(controller.phase, AppPhase.ready);
    expect(controller.bleBatchDownloadActive, isFalse);
  });

  test('a paused take refuses the batch with no pull', () async {
    final pausedBle = _Ble();
    final paused = _FlagsController(ble: pausedBle, pausedTake: true)
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..files = [OfflineFileEntry(fileId: 102, sizeBytes: 20)];
    addTearDown(paused.dispose);

    final outcome = await paused.downloadFilesOverBle([102]);
    expect(pausedBle.downloads, isEmpty);
    expect(outcome.downloaded, 0);
    expect(outcome.remainingIds, [102]);
    expect(paused.errorMessage, '录音保存后再下载');
    expect(paused.batchProgress, isNull);
    expect(paused.bleBatchDownloadActive, isFalse);
  });

  test('a pending device delete refuses the batch with no pull', () async {
    await loadMissingFiles([102]);
    controller.deletingDeviceFileIds.add(99);

    final outcome = await controller.downloadFilesOverBle([102]);
    expect(ble.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(controller.errorMessage, '当前传输结束后再下载');
    expect(controller.batchProgress, isNull);
  });

  test('an active Wi-Fi export refuses the batch with no pull', () async {
    await loadMissingFiles([102]);
    controller.exportProgress = ExportProgress(phase: ExportPhase.transferring);

    final outcome = await controller.downloadFilesOverBle([102]);
    expect(ble.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(controller.errorMessage, '当前传输结束后再下载');
    expect(controller.batchProgress, isNull);
    controller.exportProgress = ExportProgress();
  });

  test('a busy phase refuses the batch with no pull', () async {
    await loadMissingFiles([102]);
    controller.phase = AppPhase.busy;

    final outcome = await controller.downloadFilesOverBle([102]);
    expect(ble.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(controller.errorMessage, '当前传输结束后再下载');
    expect(controller.batchProgress, isNull);
    controller.phase = AppPhase.ready;
  });

  test('a disconnected controller refuses the batch with no pull', () async {
    await loadMissingFiles([102]);
    controller.connected = false;
    ble.connectedFlag = false;

    final outcome = await controller.downloadFilesOverBle([102]);
    expect(ble.downloads, isEmpty);
    expect(outcome.remainingIds, [102]);
    expect(outcome.downloaded, 0);
    expect(controller.errorMessage, '请先通过 BLE 连接');

    controller.connected = true;
    ble.connectedFlag = true;
  });

  test(
    'a mid-pull disconnect stops the item promptly, not after 90 s',
    () async {
      await loadMissingFiles([102, 101]);
      final started = Stopwatch()..start();
      final work = controller.downloadFilesOverBle([102, 101]);
      await _until(() => ble.downloads.length == 1);

      // The head arrived but no slice will: the pull is inside its wait loop.
      // A drop used to be invisible there until the 90 s inactivity timeout.
      ble.drop();

      final outcome = await work.timeout(const Duration(seconds: 3));
      started.stop();

      expect(started.elapsed, lessThan(const Duration(seconds: 3)));
      expect(ble.downloads, [102], reason: 'the second item is never pulled');
      expect(outcome.downloaded, 0);
      expect(outcome.cancelled, isFalse);
      expect(outcome.remainingIds, [102, 101]);
      expect(outcome.failed, hasLength(1));
      expect(outcome.failed.single.fileId, 102);
      expect(outcome.failed.single.reason, '连接中断');
      expect(controller.downloadingFileId, isNull);
      expect(controller.batchProgress, isNull);
      expect(controller.bleBatchDownloadActive, isFalse);
    },
  );

  // ── user cancellation (single file and batch) ───────────────────────
  String exportPath(int fileId) =>
      '${directory.path}/AnkerRecorder/exports/$fileId.opus';

  test(
    'cancelling a manual download restores state and leaves no error',
    () async {
      const fileId = 104;
      // Two 20 ms frames: one slice arrives, the rest never will.
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 40);
      controller.errorMessage = '连接中断';

      final work = controller.downloadFileOverBle(entry);
      await _until(() => ble.downloads.contains(fileId));
      expect(controller.downloadingFileId, fileId);
      expect(controller.canCancelBleDownload, isTrue);
      expect(controller.bleDownloadProgress?.fileId, fileId);
      expect(controller.bleDownloadProgress?.received, 0);
      expect(controller.bleDownloadProgress?.expected, 320);

      ble.emitSlice(0);
      await _until(() => controller.bleDownloadProgress?.received == 160);
      expect(controller.statusMessage, contains('50%'));
      expect(controller.statusMessage, contains('160 B / 320 B'));

      controller.cancelBleDownload();
      await work.timeout(const Duration(seconds: 3));

      expect(controller.downloadingFileId, isNull);
      expect(controller.activeBleDownloadFileId, isNull);
      expect(controller.bleDownloadProgress, isNull);
      expect(controller.canCancelBleDownload, isFalse);
      expect(controller.statusMessage, '已取消下载');
      expect(
        controller.errorMessage,
        isNull,
        reason: 'the pre-download error and any cancel failure are cleared',
      );
      expect(controller.phase, AppPhase.ready);
      expect(controller.canDownloadOverBle, isTrue);
      expect(controller.batchProgress, isNull);
      expect(File(exportPath(fileId)).existsSync(), isFalse);
      expect(
        File('${exportPath(fileId)}.part').existsSync(),
        isFalse,
        reason: 'a cancelled pull removes its scratch file',
      );
    },
  );

  test('an explicit download after a cancellation is not suppressed', () async {
    const fileId = 105;
    final first = controller.downloadFileOverBle(
      OfflineFileEntry(fileId: fileId, sizeBytes: 40),
    );
    await _until(() => ble.downloads.length == 1);
    controller.cancelBleDownload();
    await first.timeout(const Duration(seconds: 3));
    expect(controller.statusMessage, '已取消下载');

    // The cancelled id stays eligible for an explicit retry; the automatic
    // pass has its own suppression, covered by the next test.
    final second = controller.downloadFileOverBle(
      OfflineFileEntry(fileId: fileId, sizeBytes: 20),
    );
    await _until(() => ble.downloads.length == 2);
    expect(ble.downloads, [fileId, fileId]);
    expect(controller.downloadingFileId, fileId);
    expect(controller.canCancelBleDownload, isTrue);

    controller.cancelBleDownload();
    await second.timeout(const Duration(seconds: 3));
    expect(controller.statusMessage, '已取消下载');
    expect(controller.errorMessage, isNull);
  });

  test(
    'a cancelled manual download is not re-pulled by the auto pass',
    () async {
      const cancelledId = 201;
      const otherId = 202;
      final first = controller.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 40),
      );
      await _until(() => ble.downloads.contains(cancelledId));
      controller.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));
      expect(controller.statusMessage, '已取消下载');

      // The automatic pass now sees both ids missing, but the user already
      // decided against 201: it must only pull 202.
      await controller.listFiles();
      ble.filePage([otherId, cancelledId]);
      await _until(() => ble.downloads.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(ble.downloads, [
        cancelledId,
        otherId,
      ], reason: 'a cancellation beats the background pass');
      expect(controller.activeBleDownloadFileId, otherId);
    },
  );

  test(
    'a generation-less 1A/0E page does not clear the cancel suppression',
    () async {
      const cancelledId = 211;
      const otherId = 212;
      final first = controller.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 20),
      );
      await _until(() => ble.downloads.contains(cancelledId));
      controller.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));

      // A stale single page (1A/0E, no generation) that omits the cancelled
      // id. It is one page of a larger list, not proof the id is gone.
      ble.singleFilePage(const []);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // The complete inventory lists both ids. Only the un-cancelled one may
      // be pulled; the auto pass is serial, so finish 212 and see whether the
      // suppressed id comes back.
      await controller.listFiles();
      ble.filePage([cancelledId, otherId]);
      await _until(() => ble.downloads.length == 2);
      ble.finish();
      await _until(() => !controller.autoTransferActive);

      expect(
        ble.downloads.where((id) => id == cancelledId),
        [cancelledId],
        reason: 'the single page must not resurrect the cancelled id',
      );
      expect(ble.downloads, [cancelledId, otherId]);
    },
  );

  test(
    'a non-empty generation-less 1A/0E page does not prune the suppression',
    () async {
      const cancelledId = 215;
      const pageId = 216;
      const otherId = 217;
      final first = controller.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 20),
      );
      await _until(() => ble.downloads.contains(cancelledId));
      controller.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));

      // A single page that lists some other recording but not the cancelled
      // id. It is still one page of a larger list, so it is not evidence that
      // the device dropped the id. Keep the auto pass off while this page is
      // consumed so it cannot pull the page-only id in the background.
      controller.autoRealtime = false;
      ble.singleFilePage(const [pageId]);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(controller.files.map((file) => file.fileId), [pageId]);
      controller.autoRealtime = true;

      await controller.listFiles();
      ble.filePage([cancelledId, otherId]);
      await _until(() => ble.downloads.length == 2);
      ble.finish();
      await _until(() => !controller.autoTransferActive);

      expect(
        ble.downloads.where((id) => id == cancelledId),
        [cancelledId],
        reason: 'a non-empty single page must not resurrect the cancelled id',
      );
      expect(ble.downloads, [cancelledId, otherId]);
    },
  );

  test(
    'an empty complete inventory does not clear the cancel suppression',
    () async {
      const cancelledId = 221;
      const otherId = 222;
      final first = controller.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 20),
      );
      await _until(() => ble.downloads.contains(cancelledId));
      controller.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));

      // A complete but empty page proves nothing about an id the device may
      // still hold, so the suppression must survive it.
      await controller.listFiles();
      ble.filePage(const []);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      await controller.listFiles();
      ble.filePage([cancelledId, otherId]);
      await _until(() => ble.downloads.length == 2);
      ble.finish();
      await _until(() => !controller.autoTransferActive);

      expect(ble.downloads, [
        cancelledId,
        otherId,
      ], reason: 'an empty inventory must not prune the suppression');
    },
  );

  test(
    'a complete non-empty inventory does prune the cancel suppression',
    () async {
      const cancelledId = 241;
      const otherId = 242;
      final first = controller.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 20),
      );
      await _until(() => ble.downloads.contains(cancelledId));
      controller.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));

      // A complete, non-empty inventory that really omits the id is the one
      // piece of evidence that retires the suppression.
      await controller.listFiles();
      ble.filePage([otherId]);
      await _until(() => ble.downloads.length == 2);
      ble.finish();
      await _until(() => !controller.autoTransferActive);

      // The id is listed again by a later complete inventory. Because the
      // previous complete list proved it gone, the background pass may pull
      // it again; without the prune this would stay suppressed forever.
      await controller.listFiles();
      ble.filePage([cancelledId, otherId]);
      await _until(() => ble.downloads.length == 3);
      ble.finish();
      await _until(() => !controller.autoTransferActive);

      expect(ble.downloads, [
        cancelledId,
        otherId,
        cancelledId,
      ], reason: 'a complete inventory is allowed to prune the suppression');
    },
  );

  test(
    'cancelling the in-flight batch item stops the batch without a fake error',
    () async {
      await loadMissingFiles([102, 101]);
      final work = controller.downloadFilesOverBle([102, 101]);
      await _until(() => ble.downloads.length == 1);
      expect(controller.bleBatchDownloadActive, isTrue);
      expect(controller.canCancelBleDownload, isTrue);

      controller.cancelBleDownload();
      final outcome = await work.timeout(const Duration(seconds: 3));

      expect(outcome.cancelled, isTrue);
      expect(outcome.downloaded, 0);
      expect(outcome.skipped, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingIds, [102, 101]);
      expect(ble.downloads, [102], reason: 'the second item is never pulled');
      expect(controller.statusMessage, '已停止批量下载');
      expect(controller.errorMessage, isNull);
      expect(controller.downloadingFileId, isNull);
      expect(controller.batchProgress, isNull);
      expect(controller.bleBatchDownloadActive, isFalse);
      expect(controller.canCancelBleDownload, isFalse);
      expect(controller.phase, AppPhase.ready);
    },
  );

  test('a batch stop after the first 1A/07 lets that item finish and keeps the '
      'next one pending', () async {
    await loadMissingFiles([102, 101]);
    final work = controller.downloadFilesOverBle([102, 101]);

    // The first item's 1A/07 is already on the wire. Stopping now must not
    // abandon it: truncating the transport would leave a `.part` and lose
    // an item the device is already sending.
    await _until(() => ble.downloads.length == 1);
    final part = File('${exportPath(102)}.part');
    await _until(part.existsSync);
    controller.cancelBleBatchDownload();
    expect(controller.bleBatchDownloadCancelRequested, isTrue);
    expect(controller.bleBatchDownloadActive, isTrue);

    // The in-flight pull keeps running under the soft stop.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(controller.bleBatchDownloadActive, isTrue);
    expect(controller.downloadingFileId, 102);
    expect(part.existsSync(), isTrue);
    expect(controller.statusMessage, isNot('已停止批量下载'));

    ble.finish();
    final outcome = await work.timeout(const Duration(seconds: 5));

    expect(outcome.downloaded, 1);
    expect(outcome.skipped, 0);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingIds, [101]);
    expect(outcome.cancelled, isTrue);
    expect(ble.downloads, [102], reason: 'the second item is never pulled');
    expect(_pullRequests(ble), 1);
    expect(File(exportPath(102)).existsSync(), isTrue);
    expect(part.existsSync(), isFalse, reason: 'the completed part is renamed');
    expect(controller.localPathFor(102), isNotNull);
    expect(controller.localPathFor(101), isNull);
    expect(controller.statusMessage, '已停止批量下载');
    expect(controller.errorMessage, isNull);
    expect(controller.downloadingFileId, isNull);
    expect(controller.batchProgress, isNull);
    expect(controller.bleBatchDownloadActive, isFalse);
    expect(controller.bleBatchDownloadCancelRequested, isFalse);
    expect(controller.phase, AppPhase.ready);
  });

  test(
    'a batch stop during its only item reports it as completed and cancelled',
    () async {
      await loadMissingFiles([102]);
      final work = controller.downloadFilesOverBle([102]);

      await _until(() => ble.downloads.length == 1);
      controller.cancelBleBatchDownload();
      expect(controller.bleBatchDownloadCancelRequested, isTrue);

      // The last item has no next iteration that could observe the flag; the
      // natural loop exit has to report the stop itself.
      ble.finish();
      final outcome = await work.timeout(const Duration(seconds: 5));

      expect(outcome.downloaded, 1);
      expect(outcome.skipped, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingIds, isEmpty);
      expect(outcome.cancelled, isTrue);
      expect(ble.downloads, [102]);
      expect(_pullRequests(ble), 1);
      expect(File(exportPath(102)).existsSync(), isTrue);
      expect(File('${exportPath(102)}.part').existsSync(), isFalse);
      expect(controller.localPathFor(102), isNotNull);
      expect(controller.statusMessage, '已停止批量下载');
      expect(controller.errorMessage, isNull);
      expect(controller.downloadingFileId, isNull);
      expect(controller.batchProgress, isNull);
      expect(controller.bleBatchDownloadActive, isFalse);
      expect(controller.bleBatchDownloadCancelRequested, isFalse);
      expect(controller.phase, AppPhase.ready);
    },
  );

  test(
    'a stop during the last item after an earlier failure is a cancellation, '
    'not an unfinished batch',
    () async {
      await loadMissingFiles([102, 101]);
      // 102 fails on its own (not a disconnect). The unfinished set then holds
      // 102 forever, so a stop during the final item (101) used to be reported
      // as "未完成" and the completion path scheduled a background re-pull.
      ble.failDownloads.add(102);
      final work = controller.downloadFilesOverBle([102, 101]);

      // 102 was attempted and failed; 101's 1A/07 is on the wire and waits
      // for slices, so the batch is still running under the soft stop.
      await _until(() => ble.downloads.length == 2);
      expect(ble.downloads, [102, 101]);
      expect(controller.bleBatchDownloadActive, isTrue);
      expect(controller.downloadingFileId, 101);

      // Put the background pass back to its production default before the
      // stop: with `autoRealtime = false` (the fixture default) the "no third
      // 1A/07" assertion below would pass vacuously.
      controller.autoRealtime = true;
      controller.cancelBleBatchDownload();
      expect(controller.bleBatchDownloadCancelRequested, isTrue);
      ble.finish();

      final outcome = await work.timeout(const Duration(seconds: 5));

      expect(outcome.cancelled, isTrue);
      expect(outcome.downloaded, 1);
      expect(outcome.skipped, 0);
      expect(outcome.failed, hasLength(1));
      expect(outcome.failed.single.fileId, 102);
      expect(outcome.failed.single.reason, '下载失败');
      expect(outcome.remainingIds, [102]);
      expect(ble.downloads, [102, 101], reason: 'the failed id is not retried');
      expect(_pullRequests(ble), 2);
      expect(controller.localPathFor(101), isNotNull);
      expect(controller.localPathFor(102), isNull);
      expect(controller.statusMessage, '已停止批量下载');
      expect(controller.errorMessage, isNull);
      expect(controller.downloadingFileId, isNull);
      expect(controller.batchProgress, isNull);
      expect(controller.bleBatchDownloadActive, isFalse);
      expect(controller.bleBatchDownloadCancelRequested, isFalse);
      expect(controller.phase, AppPhase.ready);

      // A cancelled batch must not schedule its own follow-up pass, so the
      // failed id gets no third 1A/07 once the 200 ms timer would have fired.
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(ble.downloads, [102, 101]);
      expect(_pullRequests(ble), 2);
      expect(controller.autoTransferActive, isFalse);
      expect(controller.statusMessage, '已停止批量下载');
      expect(controller.errorMessage, isNull);
    },
  );

  test(
    'a foreground download conversion failure still reports the fixed message',
    () async {
      const fileId = 107;
      // The foreground branch is the one the user asked for: unlike the quiet
      // catalogue pass, it must still surface the retryable message.
      // A dedicated link: the shared fixture is disposed by the enclosing
      // controller's tear-down (which runs last), so it must stay private.
      final failingBle = _Ble();
      final failing =
          RecorderController(
              loadPersistedState: false,
              ble: failingBle,
              wavConverter: (path) async => throw StateError('bad opus'),
            )
            ..connected = true
            ..encryptReady = true
            // The fixed retryable message only exists when a conversion is
            // attempted, so this case keeps the opt-in on.
            ..autoGenerateWav = true
            ..phase = AppPhase.ready;
      addTearDown(failing.dispose);

      final work = failing.downloadFileOverBle(
        OfflineFileEntry(fileId: fileId, sizeBytes: 20),
      );
      await _until(() => failingBle.downloads.contains(fileId));
      failingBle.finish();
      await work.timeout(const Duration(seconds: 3));

      expect(failing.localPathFor(fileId), isNotNull);
      expect(failing.statusMessage, '已下载 文件 $fileId');
      expect(failing.errorMessage, '无法准备播放，录音已保留，请重试');
      expect(failing.downloadingFileId, isNull);
    },
  );

  // The storage-format policy defaults to keeping only the raw `.opus`. These
  // two cases own their controllers: the shared setUp one runs with
  // `autoGenerateWav = true` to keep the historical conversion semantics, and
  // it cannot count converter calls.
  test('默认策略下前台下载只登记 .opus、不调用转换器', () async {
    var calls = 0;
    final quietBle = _Ble();
    final policy =
        RecorderController(
            loadPersistedState: false,
            ble: quietBle,
            wavConverter: (path) async {
              calls++;
              return path;
            },
          )
          ..connected = true
          ..encryptReady = true
          ..phase = AppPhase.ready;
    addTearDown(policy.dispose);

    final work = policy.downloadFileOverBle(
      OfflineFileEntry(fileId: 109, sizeBytes: 20),
    );
    await _until(() => quietBle.downloads.contains(109));
    quietBle.finish();
    await work.timeout(const Duration(seconds: 3));

    expect(
      calls,
      0,
      reason: 'the default policy must not start a WAV conversion',
    );
    expect(policy.localPathFor(109)!.endsWith('.opus'), isTrue);
    expect(policy.statusMessage, '已下载 文件 109');
    expect(
      File('${directory.path}/AnkerRecorder/exports/109.wav').existsSync(),
      isFalse,
    );
  });

  test('默认策略下后台自动补传不转码', () async {
    var calls = 0;
    final quietBle = _Ble();
    final policy =
        RecorderController(
            loadPersistedState: false,
            ble: quietBle,
            wavConverter: (path) async {
              calls++;
              return path;
            },
          )
          ..connected = true
          ..encryptReady = true
          ..phase = AppPhase.ready;
    addTearDown(policy.dispose);

    // `autoRealtime` stays at its default (on): the page arms the background
    // pass without any explicit download request.
    await policy.listFiles();
    quietBle.filePage([250]);
    await _until(() => quietBle.downloads.contains(250));
    quietBle.finish();
    await _until(() => !policy.autoTransferActive);

    expect(
      calls,
      0,
      reason: 'the background pass must not start a WAV conversion either',
    );
    expect(policy.localPathFor(250)!.endsWith('.opus'), isTrue);
    expect(
      File('${directory.path}/AnkerRecorder/exports/250.wav').existsSync(),
      isFalse,
    );
  });
}

int _pullRequests(_Ble ble) => ble.writes
    .where((frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x07)
    .length;

Future<void> _until(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(
    ready(),
    isTrue,
    reason: 'BLE operation did not reach the expected state',
  );
}

class _Ble extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final downloads = <int>[];
  final writes = <List<int>>[];
  final failDownloads = <int>{};
  bool connectedFlag = true;

  /// A real link drop: `isConnected` flips first, then the controller's
  /// connection listener runs. A mid-pull drop must cancel the pull.
  void drop() {
    connectedFlag = false;
    _connection.add(false);
  }

  // The list reports 20 units per frame; finish() sends one 160-byte frame.
  void filePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
      data.setUint32(10 + i * 12, listSize, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// A generation-less `1A/0E` single page (8 B per entry, no end time).
  void singleFilePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 8)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 8, ids[i], Endian.little);
      data.setUint32(6 + i * 8, listSize, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  // Firmware 03.56 refusal: success status byte, lone FF payload.
  void refuseFileList() => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x1B,
      cmdId: 0x0E,
      payload: Uint8List.fromList(const [0xFF]),
    ),
  );

  void finish() {
    emitSlice(0);
    _emit(0x0A, Uint8List(10));
  }

  /// One 1A08 slice frame: 9-byte prefix + [seq u32][flags][160 B payload].
  void emitSlice(int seq) {
    final raw = Uint8List(175)..fillRange(15, 174, 1);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw[14] = 0xbc;
    _emit(0x08, raw);
  }

  void _emit(int id, Uint8List raw) => _packets.add(
    DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: 0x1A,
      cmdId: id,
      payload: Uint8List(0),
    ),
  );

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => _connection.stream;
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => connectedFlag;
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame[5] == 0x1A && frame[6] == 0x07) {
      final id = readU32Le(Uint8List.fromList(frame), 13);
      downloads.add(id);
      if (failDownloads.contains(id)) throw StateError('BLE request failed');
      _emit(0x07, Uint8List(10));
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

/// Real controller with one production flag forced on, so the batch guard can
/// be tested without a real drop/auto-transfer session.
class _FlagsController extends RecorderController {
  _FlagsController({
    required BleService ble,
    this.unknownTake = false,
    this.autoTransfer = false,
    this.pausedTake = false,
  }) : super(loadPersistedState: false, ble: ble);

  final bool unknownTake;
  final bool autoTransfer;
  final bool pausedTake;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  bool get autoTransferActive => autoTransfer;

  @override
  bool get recordingPaused => pausedTake;
}
