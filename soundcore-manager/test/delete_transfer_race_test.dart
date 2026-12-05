// R6 E: the local export catalog must never lose or fake a file that is still
// travelling over BLE.
//
//  E1  `deleteLocalExports` refuses an id whose BLE download is in flight.
//  E2  the background transfer does not register a converted path that vanished
//      between the pull finishing and the conversion/registration step.
//  E3  `_loadLocalExports` treats the directory scan as the source of truth and
//      drops a previously registered path whose file was deleted outside the app.
//  E4  a manual BLE download does not register a converted path that vanished.
//  E5/E6 a single/batch delete started during the auto-transfer startup window
//      (autoTransferActive but phase not yet busy) is refused before any
//      `1A/10` write.
//
// No device, socket or bridge is touched: `_FakeBle` replaces BleService and
// the real `BleFilePull` / `RealtimeBleStream` production paths run against
// synthetic 1A07/1A08/1B0E frames.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late _Ble ble;
  late RecorderController c;
  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp(
      'delete_race_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('delete_transfer_race_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _Ble();
    c =
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            deviceStartProbeTimeout: const Duration(milliseconds: 40),
            deviceDeleteFlushDelay: const Duration(milliseconds: 20),
            deviceDeleteRetryDelays: const [
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
            ],
            deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
            fileListQuietWindow: const Duration(milliseconds: 30),
          )
          ..connected = true
          ..encryptReady = true
          ..phase = AppPhase.ready;
  });

  tearDown(() async {
    // Finish any pull left open by a failing assertion, so its 80 ms poll
    // timers stop instead of keeping the test isolate alive.
    ble.connectedFlag = false;
    ble.emitFileHead();
    for (final seq in const [0, 1, 2]) {
      ble.emitSlice(seq);
    }
    ble.emitFileDone();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  String exportPath(int fileId) =>
      p.join(directory.path, 'AnkerRecorder', 'exports', '$fileId.opus');

  test(
    'E1: deleting a local export is refused while its BLE pull runs',
    () async {
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3);
      final path = exportPath(fileId);
      expect(File(path).existsSync(), isFalse);

      final download = c.downloadFileOverBle(entry);
      await _until(
        () => ble.pullRequests.isNotEmpty,
        reason: 'the on-demand 1A/07 pull was sent',
      );
      ble.emitFileHead();
      await Future<void>.delayed(Duration.zero);
      expect(c.downloadingFileId, fileId);
      expect(c.activeBleDownloadFileId, fileId);

      final refused = await c.deleteLocalExports([path]);
      expect(refused.deleted, 0);
      expect(refused.failed, hasLength(1));
      expect(refused.failed.single, contains('当前有导出/下载任务，请稍后重试'));
      expect(c.errorMessage, '当前有导出/下载任务，请稍后重试');
      expect(c.downloadingFileId, fileId, reason: 'the pull keeps running');

      // Let the pull finish (480 B = 3 x 160 B); the pre-check must be temporary.
      for (final seq in const [0, 1, 2]) {
        ble.emitSlice(seq);
      }
      await download;
      expect(c.downloadingFileId, isNull);
      expect(c.localPathFor(fileId), path);
      expect(File(path).existsSync(), isTrue);

      final after = await c.deleteLocalExports([path]);
      expect(after.deleted, 1, reason: 'no longer downloading');
      expect(after.failed, isEmpty);
      expect(File(path).existsSync(), isFalse);
    },
  );

  test('E2: auto transfer does not register a path that vanished', () async {
    final fileId = _newFileId();
    final path = exportPath(fileId);
    ble.deviceFiles[fileId] = _entry(fileId, frames: 3).sizeBytes;

    await c.listFiles();
    await _until(
      () => ble.pullRequests.isNotEmpty,
      timeout: const Duration(seconds: 5),
      reason: 'the background auto-transfer pull started',
    );
    ble.emitFileHead();
    await _until(
      () => File('$path.part').existsSync(),
      reason: 'the pull created its .opus.part sink',
    );
    // Emulate the in-progress target disappearing mid-pull (external cleanup /
    // user trash). The transactional writer keeps bytes in `.part` until the
    // transfer is complete, so that is the sink that can vanish mid-pull.
    File('$path.part').deleteSync();

    for (final seq in const [0, 1, 2]) {
      ble.emitSlice(seq);
    }

    await _until(
      () => !c.autoTransferActive,
      timeout: const Duration(seconds: 5),
      reason: 'the auto transfer finished',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(File(path).existsSync(), isFalse);
    expect(
      c.localPathFor(fileId),
      isNull,
      reason: 'a vanished target must not be registered as downloaded',
    );
    expect(c.exportedPaths.where((item) => item.contains('$fileId')), isEmpty);
    expect(c.errorMessage ?? '', contains('自动传输失败'));
    expect(c.statusMessage ?? '', isNot(startsWith('已自动传输')));
  });

  test(
    'E3: the local export scan drops paths deleted outside the app',
    () async {
      final realId = _newFileId();
      final phantomId = _newFileId() + 7;
      final exports = Directory(
        p.join(directory.path, 'AnkerRecorder', 'exports'),
      );
      await exports.create(recursive: true);
      final realPath = p.join(exports.path, '$realId.wav');
      await File(realPath).writeAsBytes(<int>[0, 1, 2, 3]);
      final phantomPath = p.join(exports.path, '$phantomId.wav');

      c.exportedPaths = <String>[phantomPath, realPath];
      c.localPathsByFileId
        ..clear()
        ..[phantomId] = phantomPath
        ..[realId] = realPath;

      await c.refreshLocalFiles();

      expect(c.exportedPaths, <String>[realPath]);
      expect(c.localPathFor(realId), realPath);
      expect(
        c.localPathFor(phantomId),
        isNull,
        reason: 'a catalog entry without a file must not survive the scan',
      );
    },
  );

  test('E4: a manual download does not register a vanished target', () async {
    final fileId = _newFileId();
    final entry = _entry(fileId, frames: 3);
    final path = exportPath(fileId);

    final download = c.downloadFileOverBle(entry);
    await _until(
      () => ble.pullRequests.isNotEmpty,
      reason: 'the on-demand 1A/07 pull was sent',
    );
    ble.emitFileHead();
    await _until(
      () => File('$path.part').existsSync(),
      reason: 'the pull created its .opus.part sink',
    );
    // The in-progress target disappears before conversion/registration. The
    // transactional writer has not renamed `.part` yet, so that is the sink
    // that can vanish here.
    File('$path.part').deleteSync();

    for (final seq in const [0, 1, 2]) {
      ble.emitSlice(seq);
    }
    await download;

    expect(File(path).existsSync(), isFalse);
    expect(
      c.localPathFor(fileId),
      isNull,
      reason: 'a vanished target must not be registered as downloaded',
    );
    expect(c.exportedPaths.where((item) => item.contains('$fileId')), isEmpty);
    expect(c.statusMessage ?? '', isNot(startsWith('已下载')));
    expect(c.errorMessage ?? '', contains('下载失败'));
    expect(c.downloadingFileId, isNull);
  });

  test(
    'E5: a single delete during the auto-transfer startup window is refused',
    () async {
      final autoId = _newFileId();
      final otherId = _newFileId();
      ble.deviceFiles[autoId] = 3 * OfflineFileEntry.listUnitsPerFrame;

      DeviceDeleteOutcome? outcome;
      var sawStartupWindow = false;
      c.addListener(() {
        if (sawStartupWindow ||
            !c.autoTransferActive ||
            c.phase == AppPhase.busy) {
          return;
        }
        sawStartupWindow = true;
        unawaited(
          c.deleteDeviceFileConfirmed(otherId).then((value) => outcome = value),
        );
      });

      await c.listFiles();
      await _until(
        () => sawStartupWindow,
        timeout: const Duration(seconds: 5),
        reason: 'autoTransferActive before phase=busy',
      );
      await _until(
        () => outcome != null,
        reason: 'the delete was answered during the startup window',
      );

      expect(outcome!.deleted, isFalse);
      expect(outcome!.failure, DeviceDeleteFailure.busy);
      expect(c.deletingDeviceFileIds, isEmpty);
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'no 1A/10 may be written while the auto transfer starts',
      );
      expect(c.errorMessage, contains('自动传输'));

      // Let the background transfer finish so its pull timers stop.
      await _until(
        () => ble.pullRequests.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'the auto-transfer pull started',
      );
      ble.emitFileHead();
      for (final seq in const [0, 1, 2]) {
        ble.emitSlice(seq);
      }
      await _until(
        () => !c.autoTransferActive,
        timeout: const Duration(seconds: 5),
        reason: 'the auto transfer finished',
      );
    },
  );

  test(
    'E6: a batch delete during the auto-transfer startup window is refused',
    () async {
      final autoId = _newFileId();
      final otherId = _newFileId();
      ble.deviceFiles[autoId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      c.files = [_entry(otherId, frames: 3)];
      c.selectedFileIds
        ..clear()
        ..add(otherId);
      c.selecting = true;

      DeviceDeleteBatchOutcome? outcome;
      var sawStartupWindow = false;
      c.addListener(() {
        if (sawStartupWindow ||
            !c.autoTransferActive ||
            c.phase == AppPhase.busy) {
          return;
        }
        sawStartupWindow = true;
        unawaited(
          c.deleteSelectedDeviceFilesConfirmed().then(
            (value) => outcome = value,
          ),
        );
      });

      await c.listFiles();
      await _until(
        () => sawStartupWindow,
        timeout: const Duration(seconds: 5),
        reason: 'autoTransferActive before phase=busy',
      );
      await _until(
        () => outcome != null,
        reason: 'the batch delete was answered during the startup window',
      );

      expect(outcome!.deleted, 0);
      expect(outcome!.failed, [otherId]);
      expect(outcome!.results.single.failure, DeviceDeleteFailure.busy);
      expect(c.deletingDeviceFileIds, isEmpty);
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'no 1A/10 may be written while the auto transfer starts',
      );

      await _until(
        () => ble.pullRequests.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'the auto-transfer pull started',
      );
      ble.emitFileHead();
      for (final seq in const [0, 1, 2]) {
        ble.emitSlice(seq);
      }
      await _until(
        () => !c.autoTransferActive,
        timeout: const Duration(seconds: 5),
        reason: 'the auto transfer finished',
      );
    },
  );

  test(
    'E7: cancelling a download reopens the delete gate and writes 1A/10 first',
    () async {
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3);
      c.files = [entry];
      ble.deviceFiles[fileId] = entry.sizeBytes;

      final download = c.downloadFileOverBle(entry);
      await _until(
        () => ble.pullRequests.isNotEmpty,
        reason: 'the on-demand 1A/07 pull was sent',
      );
      ble.emitFileHead();
      await _until(
        () => c.downloadingFileId == fileId,
        reason: 'the pull owns the id before the cancel',
      );

      // The user cancels the in-flight download: the row must become
      // deletable again instead of staying locked by the dead pull.
      c.cancelBleDownload();
      await download.timeout(const Duration(seconds: 3));
      expect(c.downloadingFileId, isNull);

      final outcome = await c.deleteDeviceFileConfirmed(fileId);

      expect(outcome.deleted, isTrue);
      expect(outcome.failure, isNull);
      expect(c.files.where((file) => file.fileId == fileId), isEmpty);

      // Exactly one 1A/10, carrying the id in the payload at offset 9, and it
      // must precede the fresh 1B/0E inventory that confirms the deletion.
      final deletes = ble.deleteFrames;
      expect(deletes, hasLength(1));
      final delete = deletes.single;
      expect(delete[5], 0x1A);
      expect(delete[6], 0x10);
      expect(readU32Le(Uint8List.fromList(delete), 9), fileId);
      final deleteIndex = ble.writes.indexOf(delete);
      final listIndex = ble.writes.indexWhere(
        (frame) =>
            frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E,
      );
      expect(deleteIndex, greaterThanOrEqualTo(0));
      expect(
        listIndex,
        greaterThan(deleteIndex),
        reason: 'the confirmation inventory follows the delete write',
      );
    },
  );

  test(
    'E8: a bad derived WAV does not hide the exact .opus from completion',
    () async {
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3); // 480 B / 60 ms
      final exports = Directory(
        p.join(directory.path, 'AnkerRecorder', 'exports'),
      );
      await exports.create(recursive: true);
      final opusPath = p.join(exports.path, '$fileId.opus');
      await File(opusPath).writeAsBytes(opusPayload(3));
      // A conversion that produced only a 12-byte RIFF/WAVE stub. The
      // catalogue still prefers the `.wav`, so completion must fall back to
      // the byte-exact canonical `.opus` instead of reporting "missing".
      final wavPath = p.join(exports.path, '$fileId.wav');
      await File(wavPath).writeAsBytes(<int>[
        ...'RIFF'.codeUnits,
        0,
        0,
        0,
        0,
        ...'WAVE'.codeUnits,
      ]);
      c.files = [entry];
      await c.refreshLocalFiles();
      expect(
        c.localPathFor(fileId),
        wavPath,
        reason: 'the catalogue registers the derived WAV first',
      );

      final outcome = await c.downloadFilesOverBle([fileId]);

      expect(outcome.skipped, 1);
      expect(outcome.downloaded, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingIds, isEmpty);
      expect(
        ble.pullRequests,
        isEmpty,
        reason: 'the exact .opus is a complete local copy; no 1A/07',
      );
    },
  );

  test(
    'E9: an equal-length .opus.bin never counts as a complete local copy',
    () async {
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3);
      final exports = Directory(
        p.join(directory.path, 'AnkerRecorder', 'exports'),
      );
      await exports.create(recursive: true);
      final binPath = p.join(exports.path, '$fileId.opus.bin');
      // Same length as the device payload, but the raw undecrypted fallback
      // proves nothing: the batch must pull the real `.opus`.
      await File(binPath).writeAsBytes(opusPayload(3));
      c.files = [entry];
      await c.refreshLocalFiles();
      expect(c.localPathFor(fileId), binPath);

      final download = c.downloadFilesOverBle([fileId]);
      await _until(
        () => ble.pullRequests.isNotEmpty,
        reason: 'the batch sent 1A/07 for the inexact copy',
      );
      ble.emitFileHead();
      final partPath = p.join(exports.path, '$fileId.opus.part');
      await _until(
        () => File(partPath).existsSync(),
        reason: 'the pull created its .opus.part sink',
      );
      for (final seq in const [0, 1, 2]) {
        ble.emitSlice(seq);
      }
      final outcome = await download;

      expect(outcome.downloaded, 1);
      expect(outcome.skipped, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingIds, isEmpty);
      expect(c.localPathFor(fileId), exportPath(fileId));
      expect(File(exportPath(fileId)).existsSync(), isTrue);
    },
  );
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

int _idCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// ── fake BLE ─────────────────────────────────────────────────────────────

class _Ble extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  bool connectedFlag = true;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_isListRequest(frame)) {
      final snapshot = Map<int, int>.of(deviceFiles);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (connectedFlag) emitListPage(snapshot);
      });
    }
    if (_isDeleteRequest(frame)) {
      final id = readU32Le(Uint8List.fromList(frame), 9);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (!connectedFlag) return;
        deviceFiles.remove(id);
        emitDeleteAck();
      });
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  /// `1A/07` requests with realtimeFlag 0 (BleFilePull), not the live stream's
  /// own realtime re-arm requests.
  List<List<int>> get pullRequests => writes
      .where(
        (frame) =>
            frame.length >= 18 &&
            frame[5] == 0x1A &&
            frame[6] == 0x07 &&
            frame[17] == 0,
      )
      .toList();

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  void emitListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var o = 2;
    for (final entry in entries.entries) {
      data.setUint32(o, entry.key, Endian.little);
      o += 4;
      data.setUint32(o, entry.key + 1, Endian.little);
      o += 4;
      data.setUint32(o, entry.value, Endian.little);
      o += 4;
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

  /// A 1A/07 file head with no usable secret; `BleFilePull` only needs the
  /// packet to release its 15 s "waiting for head" gate.
  void emitFileHead({int fileId = 0}) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x07,
        payload: u32Le(fileId),
      ),
    );
  }

  /// One 1A08 slice frame: 9-byte prefix + [seq u32][flags][160 B payload].
  void emitSlice(int seq) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? 0xbc : 0;
    }
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(0),
      ),
    );
  }

  void emitFileDone() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0A,
        payload: Uint8List(0),
      ),
    );
  }

  void emitDeleteAck() {
    if (_packets.isClosed) return;
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDeleteRequest(List<int> frame) =>
    frame.length >= 13 && frame[5] == 0x1A && frame[6] == 0x10;
