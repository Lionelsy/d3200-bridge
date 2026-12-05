// E1 preparation-phase cancellation, pinned at the controller level.
//
// `downloadFilesOverBle` reserves the link synchronously (`bleBatchDownloadActive`
// true, `batchProgress` null) and only then prepares the local catalog before
// its first `1A/07`. A stop tapped in that window must:
//  * be accepted (the button is enabled before the first item exists),
//  * finish the batch as a cancellation with every id still pending,
//  * never reach the wire, and
//  * not be swallowed when every item already has a complete local copy.
//
// The tests block the documents directory lookup so the preparation window is
// deterministic instead of racing a real directory scan.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory directory;
  late _RecordingBle ble;
  late RecorderController controller;

  void answerPathProvider(Future<String> Function() resolve) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) => resolve());
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-batch-prepare-');
    answerPathProvider(() async => directory.path);
    ble = _RecordingBle();
    controller = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..autoRealtime = false;
    controller.files = [
      OfflineFileEntry(fileId: 102, sizeBytes: 20),
      OfflineFileEntry(fileId: 101, sizeBytes: 20),
    ];
  });

  tearDown(() async {
    controller.dispose();
    ble.connectedFlag = false;
    await Future<void>.delayed(Duration.zero);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('a stop during preparation cancels before the first 1A/07', () async {
    final gate = Completer<String>();
    answerPathProvider(() => gate.future);

    final work = controller.downloadFilesOverBle([102, 101]);

    // Synchronous reservation, before the blocked preparation await.
    expect(controller.bleBatchDownloadActive, isTrue);
    expect(controller.batchProgress, isNull);
    expect(controller.phase, AppPhase.busy);
    expect(controller.statusMessage, '正在准备批量下载…');

    controller.cancelBleBatchDownload();
    expect(controller.bleBatchDownloadCancelRequested, isTrue);
    expect(
      controller.bleBatchDownloadActive,
      isTrue,
      reason: 'the preparation is still running',
    );

    gate.complete(directory.path);
    final outcome = await work.timeout(const Duration(seconds: 5));

    expect(outcome.cancelled, isTrue);
    expect(outcome.downloaded, 0);
    expect(outcome.skipped, 0);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingIds, [
      102,
      101,
    ], reason: 'nothing was pulled, so every requested id stays retryable');
    expect(
      ble.writes.where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x07,
      ),
      isEmpty,
      reason: 'a preparation stop must not emit a pull request',
    );
    expect(controller.statusMessage, '已停止批量下载');
    expect(controller.errorMessage, isNull);
    expect(controller.batchProgress, isNull);
    expect(controller.bleBatchDownloadActive, isFalse);
    expect(controller.bleBatchDownloadCancelRequested, isFalse);
    expect(controller.phase, AppPhase.ready);
  });

  test(
    'a preparation stop is not swallowed when every item is already local',
    () async {
      final exports = await Directory('${directory.path}/AnkerRecorder/exports')
          .create(recursive: true);
      // 160 B of raw Opus is exactly one frame (20 list units) of payload.
      await File('${exports.path}/101.opus').writeAsBytes(List.filled(160, 0));
      await File('${exports.path}/102.opus').writeAsBytes(List.filled(160, 0));

      final gate = Completer<String>();
      answerPathProvider(() => gate.future);

      final work = controller.downloadFilesOverBle([101, 102]);
      expect(controller.batchProgress, isNull);
      controller.cancelBleBatchDownload();
      expect(controller.bleBatchDownloadCancelRequested, isTrue);

      gate.complete(directory.path);
      final outcome = await work.timeout(const Duration(seconds: 5));

      expect(
        outcome.cancelled,
        isTrue,
        reason: 'the user stop must not be silently ignored',
      );
      expect(outcome.downloaded, 0);
      expect(outcome.skipped, 2);
      expect(outcome.remainingIds, isEmpty);
      expect(ble.writes, isEmpty);
      expect(controller.statusMessage, '已停止批量下载');
      expect(controller.errorMessage, isNull);
      expect(controller.bleBatchDownloadActive, isFalse);
      expect(controller.bleBatchDownloadCancelRequested, isFalse);
      expect(controller.phase, AppPhase.ready);
    },
  );
}

class _RecordingBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final writes = <List<int>>[];
  bool connectedFlag = true;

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
    // These tests never expect a pull; fail loudly if one is attempted.
    if (frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x07) {
      throw StateError('unexpected 1A/07 during preparation cancellation');
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}
