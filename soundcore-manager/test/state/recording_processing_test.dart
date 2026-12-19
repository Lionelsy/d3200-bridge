import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> settleUntil(bool Function() predicate) async {
    for (var i = 0; i < 200 && !predicate(); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(predicate(), isTrue, reason: 'condition did not settle');
  }

  test(
    'status 0 finalizes the take and clears once the file is saved',
    () async {
      final ble = _RecordingBle();
      const path = '/tmp/300.wav';
      final c = RecorderController(loadPersistedState: false, ble: ble);
      addTearDown(c.dispose);

      // connected=false keeps the inventory/realtime transports out of this
      // unit test; the state machine still creates a take for the 1A06 notice.
      c.connected = false;
      ble.emitRecordStarted(300);
      await Future<void>.delayed(Duration.zero);
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: 300,
          path: path,
          bytesReceived: 320,
        ),
      );
      final reference = RecordingReference(path: path);

      expect(c.recording, isTrue);
      expect(c.recordingView(reference).finalizing, isFalse);
      expect(c.recordingView(reference).audioLocked, isTrue);

      ble.emitStopStatus();
      await Future<void>.delayed(Duration.zero);

      expect(c.recording, isFalse);
      expect(c.recordingView(reference).finalizing, isTrue);
      expect(c.recordingView(reference).audioLocked, isTrue);

      // The realtime stream reports the finished take, then the local WAV is
      // complete: the take must unlock without any transcription step.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(fileId: 300, path: path, bytesReceived: 320),
      );
      await settleUntil(() => !c.recordingView(reference).audioLocked);

      expect(c.recordingView(reference).finalizing, isFalse);
      expect(c.recordingView(reference).live, isFalse);
    },
  );

  test(
    'device refresh waits for the final inventory page and coalesces pulls',
    () async {
      final ble = _RecordingBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..autoRealtime = false;
      addTearDown(c.dispose);
      var completed = false;
      final refresh = c.refreshDeviceFiles().then((_) => completed = true);
      final repeated = c.refreshDeviceFiles();
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      ble.filePage(List.generate(10, (i) => 100 + i));
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(c.files, hasLength(10));
      expect(completed, isFalse);
      ble.filePage([110]);
      await refresh.timeout(const Duration(seconds: 1));
      await repeated;
      expect(c.files, hasLength(11));
    },
  );

  testWidgets('device refresh times out without removing existing recordings', (
    tester,
  ) async {
    final c =
        RecorderController(loadPersistedState: false, ble: _RecordingBle())
          ..connected = true
          ..autoRealtime = false
          ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 160)];
    addTearDown(c.dispose);
    final refresh = c.refreshDeviceFiles();
    await tester.pump();
    await tester.pump(const Duration(seconds: 21));
    await refresh;
    expect(c.errorMessage, '刷新超时，请下拉重试');
    expect(c.files.single.fileId, 100);
  });

  test(
    'active recording cannot be renamed shared or removed from the catalog',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'soundcore-active-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/128.wav');
      await file.writeAsBytes([1, 2, 3]);
      final c = RecorderController(loadPersistedState: false)
        ..recording = true
        ..realtimeState = const RealtimeStreamState(active: true, fileId: 128)
        ..exportedPaths = [file.path];
      addTearDown(c.dispose);
      expect(() => c.renameLocalExport(file.path, 'Busy'), throwsStateError);
      expect(() => c.prepareLocalSharePaths([file.path]), throwsStateError);
      final deleted = await c.deleteLocalExports([file.path]);
      expect(deleted.deleted, 0);
      expect(c.exportedPaths, [file.path]);
      expect(await file.exists(), isTrue);
    },
  );

  test('share sidecars are written inside the per-file test root', () async {
    final directory = await Directory.systemTemp.createTemp(
      'soundcore-share-source-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/128.wav');
    await file.writeAsBytes([1, 2, 3]);
    final c = RecorderController(loadPersistedState: false)
      ..transcriptsByPath[file.path] = '说话人 1：你好';
    addTearDown(c.dispose);

    final paths = await c.prepareLocalSharePaths([file.path]);

    expect(paths, [
      file.path,
      p.join((await appTestShareDir()).path, '128.txt'),
    ]);
    expect(
      isInsideAppTestRoot(paths.last),
      isTrue,
      reason: 'share must not fall back to a shared systemTemp/AnkerRecorder',
    );
    expect(await File(paths.last).readAsString(), '说话人 1：你好');
  });

  test(
    'a skipped list refresh is not an empty or failed inventory',
    () async {
      final ble = _RecordingBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 160)];
      addTearDown(c.dispose);

      // Offline: the request is skipped, existing rows stay and nothing is
      // reported as an empty/failed load.
      c.connected = false;
      await c.refreshDeviceFiles();
      expect(c.deviceLibraryLoaded, isTrue);
      expect(c.deviceLibraryLoadFailed, isFalse);
      expect(c.deviceFilesLoading, isFalse);
      expect(c.files.single.fileId, 100);
      expect(c.errorMessage, isNull);

      // An active export also skips the list instead of clobbering it.
      c
        ..connected = true
        ..exportProgress = ExportProgress(
          phase: ExportPhase.transferring,
          totalFiles: 1,
        );
      await c.refreshDeviceFiles();
      expect(c.deviceLibraryLoaded, isTrue);
      expect(c.deviceLibraryLoadFailed, isFalse);
      expect(c.files.single.fileId, 100);
      expect(c.errorMessage, isNull);
    },
  );

  test(
    'a list write failure ends loading and marks the inventory failed',
    () async {
      final ble = _RecordingBle()..failWrites = true;
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 160)];
      addTearDown(c.dispose);

      await c.refreshDeviceFiles();

      expect(c.deviceLibraryLoaded, isTrue);
      expect(c.deviceLibraryLoadFailed, isTrue);
      expect(c.deviceFilesLoading, isFalse);
      expect(c.files.single.fileId, 100, reason: 'old rows are not wiped');
      // The concrete wire cause is surfaced; the generic list copy is only a
      // fallback for a failure without one.
      expect(c.errorMessage, contains('写失败'));
    },
  );

  test('the list marks loading while its generation is in flight', () async {
    final ble = _RecordingBle();
    final c = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..autoRealtime = false;
    addTearDown(c.dispose);

    final refresh = c.refreshDeviceFiles();
    await Future<void>.delayed(Duration.zero);
    expect(c.deviceLibraryLoaded, isFalse);
    expect(c.deviceFilesLoading, isTrue);
    expect(c.deviceLibraryLoadFailed, isFalse);

    // A full page means "more pages"; the loading flag must stay set until
    // the terminal page arrives.
    ble.filePage(List.generate(10, (i) => 100 + i));
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(c.deviceLibraryLoaded, isFalse);
    expect(c.deviceFilesLoading, isTrue);
    expect(c.files, hasLength(10));

    ble.filePage([110]);
    await refresh.timeout(const Duration(seconds: 2));

    expect(c.deviceLibraryLoaded, isTrue);
    expect(c.deviceFilesLoading, isFalse);
    expect(c.deviceLibraryLoadFailed, isFalse);
    expect(
      c.files.map((entry) => entry.fileId),
      unorderedEquals([...List.generate(10, (i) => 100 + i), 110]),
    );
  });

  test(
    'deleting a local export clears localPathFor and re-lists the device row',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'soundcore-delete-index-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/128.wav');
      await file.writeAsBytes(wavForOpus(opusFrameBytes));
      final c = RecorderController(loadPersistedState: false)
        ..files = [
          OfflineFileEntry(
            fileId: 128,
            sizeBytes: OfflineFileEntry.listUnitsPerFrame,
          ),
        ]
        ..exportedPaths = [file.path]
        ..localPathsByFileId[128] = file.path;
      addTearDown(c.dispose);

      expect(c.localPathFor(128), file.path);
      expect(c.unexportedFiles, isEmpty);

      final deleted = await c.deleteLocalExports([file.path]);
      expect(deleted.deleted, 1);
      expect(c.exportedPaths, isEmpty);
      expect(
        c.localPathFor(128),
        isNull,
        reason: 'a deleted export must not stay mapped to a local path',
      );
      expect(c.unexportedFiles.map((entry) => entry.fileId), [
        128,
      ], reason: 'the device row becomes downloadable again');
    },
  );
}

class _RecordingBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();

  /// Forces the next command writes to fail (list/delete transport errors).
  bool failWrites = false;

  /// 1A/06 carries the live file id.
  void emitRecordStarted(int fileId) => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x1A,
      cmdId: 0x06,
      payload: (ByteData(
        4,
      )..setUint32(0, fileId, Endian.little)).buffer.asUint8List(),
    ),
  );

  void emitStopStatus() => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x18,
      cmdId: 0x82,
      payload: Uint8List.fromList(const [
        0x00,
        0x01,
        0x14,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
      ]),
    ),
  );

  void filePage(List<int> ids) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 5, Endian.little);
      data.setUint32(10 + i * 12, 160, Endian.little);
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

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (failWrites) throw StateError('写失败');
  }

  @override
  Future<void> dispose() => _packets.close();
}
