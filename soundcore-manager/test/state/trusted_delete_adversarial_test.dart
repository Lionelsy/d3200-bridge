// Adversarial coverage for trusted deletion and list generations.
//
// Every scenario is controller-level (no device/UI): waiter leaks, disconnect
// behaviour, unrelated auto candidates, concurrent 1B generations, stale
// pages and selection state. The auto-delete rules themselves are covered
// by device_delete_controller/adversarial/bugfix suites and are not weakened.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;
  late Directory exportDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_r3_adv_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
    exportDir = await Directory.systemTemp.createTemp('anker_r3_adv_exports_');
    exportDirPath = exportDir.path;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    for (final dir in [settingsDir, exportDir]) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('a timed-out waiter does not leak: a second delete proceeds', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..autoAckDelete = false
      ..removeFileOnDelete = false;
    final c = _controller(ble)
      ..files = [_entry(100, frames: 3), _entry(101, frames: 3)];

    final first = await c.deleteDeviceFileConfirmed(100);
    expect(first.failure, DeviceDeleteFailure.notConfirmed);
    expect(c.isDeletingDeviceFile(100), isFalse);

    ble
      ..autoAckDelete = true
      ..removeFileOnDelete = true;
    final second = await c.deleteDeviceFileConfirmed(101);
    expect(second.deleted, isTrue);
    expect(second.failure, isNull);
    expect(c.files.map((f) => f.fileId), [100]);
    expect(ble.deleteCount(101), 1);
  });

  test(
    'disconnect aborts the waiter immediately; pending survives and retries',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final id = _freshFileId();
      ble.deviceFiles[id] = 60;
      // One unrelated device recording keeps the post-delete inventory
      // non-empty: "id absent" is then immediate evidence, in one generation.
      ble.deviceFiles[900001] = 20;
      await _seedAutoCandidate(c, ble, id);
      expect(c.pendingDeviceDeleteCount, 1);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'a link drop must not discard the auto-delete intent',
      );

      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnected');
      // The disconnect listener clears the live inventory; the retry path
      // re-reads the manifest from the next list. Seed it for the policy.
      c.files = [_entry(id, frames: 3)];
      await c.retryPendingDeviceDeletes();

      expect(ble.deleteCount(id), 1, reason: 'retry after reconnect deletes');
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('a manual confirm never clears an unrelated auto candidate', () async {
    final ble = _FakeBle();
    final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
    final candidateId = _freshFileId();
    final manualId = _freshFileId();
    ble.deviceFiles[candidateId] = 60;
    ble.deviceFiles[manualId] = 60;

    await _seedAutoCandidate(c, ble, candidateId);
    c.files = [_entry(candidateId, frames: 3), _entry(manualId, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(manualId);
    expect(outcome.deleted, isTrue);
    expect(c.pendingDeviceDeleteCount, 1);
    expect(c.files.map((f) => f.fileId), [candidateId]);

    // The retry's confirmation list must stay non-empty after the candidate is
    // deleted; the spare is added only now so it never entered the inventory
    // published during the seed.
    ble.deviceFiles[900002] = 20;
    await c.retryPendingDeviceDeletes();
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteCount(candidateId), 1);
  });

  test(
    'status0 + autoRealtime generations keep pages and the new file',
    () async {
      final ble = _FakeBle()
        ..deviceFiles[100] = 60
        ..deviceFiles[101] = 60;
      final c = _controller(ble)..files = [_entry(100, frames: 3)];

      // A live status starts an autoRealtime list; the stop immediately asks
      // for a fresh generation. Neither may drop the other's pages.
      ble.emitStatus(1);
      ble.emitStatus(0);
      await _until(
        () =>
            ble.listRequestCount >= 2 &&
            c.files.map((f) => f.fileId).toSet().containsAll(const [100, 101]),
        reason: 'both generations applied',
      );

      expect(c.recording, isFalse);
      expect(ble.listRequestCount, greaterThanOrEqualTo(2));
    },
  );

  test(
    'a late 1B page without an active generation cannot rewrite files',
    () async {
      final ble = _FakeBle()..deviceFiles[100] = 60;
      final c = _controller(ble);

      await c.listFiles();
      await _until(
        () => c.files.length == 1 && c.files.first.fileId == 100,
        reason: 'generation applied and finished',
      );
      ble.emitListPage({999: 60});
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(c.files.map((f) => f.fileId), [100]);
    },
  );

  test('selection state survives a delete in flight', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..deleteAckDelay = const Duration(milliseconds: 200);
    final c = _controller(ble)
      ..files = [_entry(100, frames: 3), _entry(101, frames: 3)]
      ..selectedFileIds.addAll(const [100, 101])
      ..selecting = true;

    final deleting = c.deleteDeviceFileConfirmed(100);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {100, 101});
    expect(c.isDeletingDeviceFile(100), isTrue);

    final outcome = await deleting;
    expect(outcome.deleted, isTrue);
    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {101});
    expect(c.files.map((f) => f.fileId), [101]);
  });

  test('disconnect during a delete is not treated as deleted', () async {
    final ble = _FakeBle()..deviceFiles[100] = 60;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];
    ble.onDeleteWrite = (_) {
      Future<void>.delayed(const Duration(milliseconds: 50), () {
        ble.emitConnection(false);
      });
    };

    final stopwatch = Stopwatch()..start();
    final outcome = await c.deleteDeviceFileConfirmed(100);
    stopwatch.stop();

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.disconnected);
    expect(
      stopwatch.elapsedMilliseconds,
      lessThan(1000),
      reason: 'the aborted waiter must not wait for the 1500 ms timeout',
    );
    expect(c.isDeletingDeviceFile(100), isFalse);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'two manual deletes for different ids keep confirmation ownership',
    () async {
      final ble = _FakeBle()
        ..deviceFiles[100] = 60
        ..deviceFiles[101] = 60
        ..deleteAckDelay = const Duration(milliseconds: 200);
      final c = _controller(ble)
        ..files = [_entry(100, frames: 3), _entry(101, frames: 3)];

      // The second id starts while the first holds the serial lock. Its ACK
      // arrives after the first flow's finally, which used to clear the shared
      // "manual confirmation active" bool: that ACK then took the generic
      // branch (status + extra publish listFiles) and a 1A/0E page could
      // rewrite `files` before the confirmation list.
      final first = c.deleteDeviceFileConfirmed(100);
      final second = c.deleteDeviceFileConfirmed(101);
      final outcomes = await Future.wait([first, second]);

      expect(outcomes.map((o) => o.deleted), everyElement(isTrue));
      expect(c.files, isEmpty);
      expect(
        ble.listRequestCount,
        2,
        reason:
            'one confirmation generation per delete, no generic list from '
            'the second ACK',
      );
      expect(c.deletingDeviceFileIds, isEmpty);
    },
  );
}

// ── controller / take helpers ────────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 300),
    fileListQuietWindow: const Duration(milliseconds: 20),
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
    clock: () => _fixedNow,
  );
  controller.encryptReady = true;
  controller.connected = true;
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

int _idCounter = 0;

/// Fixed local clock; a successful `0x18/82 01` mints a token derived from it.
final DateTime _fixedNow = DateTime.now();

/// Take token minted by the fake's [successfulStartWrites]-th App start.
int _takeTokenFor(_FakeBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

int _freshFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _idCounter++;
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

String? exportDirPath;

/// Creates one real App-owned auto-delete candidate without a BLE stream.
Future<void> _seedAutoCandidate(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  final takeToken = _takeTokenFor(ble);
  final path = p.join(exportDirPath!, '$fileId.opus');
  await File(path).writeAsBytes(List<int>.filled(480, 0x22), flush: true);
  c.files = [_entry(fileId, frames: 3)];

  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      takeToken: takeToken,
    ),
  );
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'auto candidate enqueued',
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  final Set<int> retainOnDelete = {};

  bool connectedFlag = true;
  bool? deviceInfoRecording = false;
  bool autoAckDelete = true;
  bool rejectDelete = false;
  bool removeFileOnDelete = true;
  bool rejectList = false;
  Duration deleteAckDelay = const Duration(milliseconds: 20);
  Duration listPageDelay = const Duration(milliseconds: 5);
  int listRequestCount = 0;

  /// Successful `0x18/82 01` writes; each mints the next take token.
  int successfulStartWrites = 0;
  void Function(int fileId)? onDeleteWrite;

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
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
    }
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_isListRequest(frame)) {
      listRequestCount++;
      final snapshot = Map<int, int>.of(deviceFiles);
      Future<void>.delayed(listPageDelay, () {
        if (!connectedFlag || !_open) return;
        if (rejectList) {
          _packets.add(
            DecodedPacket(
              raw: Uint8List(0),
              statusByte: 1,
              cmdType: 0x1B,
              cmdId: 0x0E,
              payload: Uint8List.fromList([0xFF]),
            ),
          );
        } else {
          emitListPage(snapshot);
        }
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      final hook = onDeleteWrite;
      if (hook != null) {
        hook(id);
        return;
      }
      if (autoAckDelete) {
        Future<void>.delayed(deleteAckDelay, () {
          if (!connectedFlag || !_open) return;
          if (!rejectDelete &&
              removeFileOnDelete &&
              !retainOnDelete.contains(id)) {
            deviceFiles.remove(id);
          }
          _packets.add(
            DecodedPacket(
              raw: Uint8List(0),
              statusByte: rejectDelete ? 0 : 1,
              cmdType: 0x1A,
              cmdId: 0x10,
              payload: Uint8List(0),
            ),
          );
        });
      } else if (removeFileOnDelete && !retainOnDelete.contains(id)) {
        deviceFiles.remove(id);
      }
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  int deleteCount(int fileId) =>
      deleteFrames.where((frame) => _deleteFileId(frame) == fileId).length;

  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_connection.isClosed) _connection.add(up);
  }

  bool get _open => !_packets.isClosed;

  void emitDeviceInfo(bool recording) {
    if (!_open) return;
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitStatus(int status) {
    if (!_open) return;
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  void emitListPage(Map<int, int> entries) {
    if (!_open) return;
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
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
