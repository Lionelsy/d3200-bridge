// The start probe only accepts a `device_info` that was *received*
// after the getDeviceInfo request was issued.
//
// `_probeDeviceRecording()` used to arm the completer before the BLE write.
// A `device_info` answer that was already in flight (the device answering an
// earlier poll, or a queued notification) could then decide whether the App
// claims the next take — recording=true blocked the start, and worse,
// recording=false minted an `_AppTake` for a take this App may not own
// (auto-delete risk).
//
// BleService stamps a monotonic receive sequence on every notification at
// decode time; the probe snapshots that sequence before writing. A packet that
// was received earlier keeps its old sequence even when its stream event is
// delivered after the write future, so it is rejected by receive order rather
// than by "did the counter move after the write".
//
// The fake models that: it advances its receive sequence when the stale answer
// is armed (before the request) and reuses it when delivering during/after the
// write.
//
// No device, socket or bridge is touched: the real `RealtimeBleStream` is driven
// with synthetic 1A06/1A08/1A0A frames.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('probe_settings_');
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
    directory = await Directory.systemTemp.createTemp('start_probe_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
  });

  tearDown(() async {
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

  test(
    'a device_info already in flight cannot answer the start probe',
    () async {
      final ble = _ProbeBle()..armStaleDeviceInfo(true);
      final c = _controller(
        ble,
        probeTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(c.dispose);
      final fileId = _newFileId();

      final start = c.startRecord();
      await _until(
        () => ble.getInfoWrites == 1,
        reason: 'the probe request was written',
      );
      // The stale answer is delivered while the write is completing. It must
      // not end the probe.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        ble.startCalls,
        0,
        reason: 'a pre-request device_info must not decide the probe',
      );

      // A fresh answer, received after the request write, does end it.
      ble.emitDeviceInfo(false);
      await start;
      expect(ble.startCalls, 1, reason: 'fresh device_info(false) allows start');

      // The fresh `false` created the `_AppTake`: the full App-stop + 1A0A
      // `done` path may delete exactly this file. A missing token would keep it.
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'realtime stream for $fileId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await _until(
        () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'the confirmed-idle probe created a deletable App take',
      );
      expect(ble.deleteTargets, [fileId]);
    },
  );

  test('a timed-out probe still starts but creates no App take', () async {
    // The only device_info is the stale idle one armed before the request and
    // delivered inside the write: receive order excludes it and the probe times
    // out.
    final ble = _ProbeBle()..armStaleDeviceInfo(false);
    final c = _controller(
      ble,
      probeTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(c.dispose);
    final fileId = _newFileId();

    await c.startRecord();
    expect(ble.startCalls, 1, reason: 'a failed probe must not block start');

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime stream for $fileId',
    );
    await _feed(c, ble, const [0, 1, 2]);
    c.files = [_entry(fileId, frames: 3)];
    // The App did stop and a complete done final arrived, but no token exists.
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty, reason: '0 次 1A/10');
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'a stale device_info delivered after the write future cannot answer '
    'the start probe',
    () async {
      // The stale answer is armed (received) before the request but delivered by
      // a zero-delay timer, i.e. *after* the write future's continuation has
      // run. A counter sampled immediately after `await writeCommand` would
      // accept it; receive order must reject it.
      final ble = _ProbeBle()
        ..armStaleDeviceInfo(false)
        ..staleAfterWrite = true;
      final c = _controller(
        ble,
        probeTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(c.dispose);

      final start = c.startRecord();
      await _until(
        () => ble.getInfoWrites == 1,
        reason: 'the probe request was written',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        ble.startCalls,
        0,
        reason: 'a stale answer delivered after the write must not decide it',
      );

      // Only a genuinely new answer (higher receive sequence) completes it.
      ble.emitDeviceInfo(false);
      await start;
      expect(ble.startCalls, 1);
    },
  );
}

// ── controller / take helpers ────────────────────────────────────────────

RecorderController _controller(
  _ProbeBle ble, {
  required Duration probeTimeout,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: probeTimeout,
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
  )
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  return controller;
}

Future<void> _feed(
  RecorderController c,
  _ProbeBle ble,
  List<int> sequences,
) async {
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytesReceived == ${sequences.length * 160}',
  );
}

/// App stop (`0x82 00`) → status 0 → 1A0A `done` final.
Future<void> _finishTake(RecorderController c, _ProbeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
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
  return seconds + 5000 + _idCounter++;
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

class _ProbeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];
  bool connectedFlag = true;

  /// Device-side inventory: a live `1A/06` announces the file, a successful
  /// delete removes it. List generations answer from this map so an
  /// autoRealtime inventory cannot wipe the manifest the delete policy needs.
  final Map<int, int> deviceFiles = {};

  /// Receive-order counter, mirroring `BleService._rxSeq`: advanced when a
  /// packet is "received", not when its stream event is delivered.
  int _rx = 0;

  /// When set, the getDeviceInfo write delivers this answer during the write,
  /// modelling a packet whose stream event was still queued when the request
  /// went out. Its receive sequence was taken by [armStaleDeviceInfo].
  bool? staleDeviceInfo;
  int? _staleRxSeq;

  /// Deliver [staleDeviceInfo] from a zero-delay timer instead of synchronously
  /// inside the write. The packet's stream event reaches the controller after
  /// the write future's continuation.
  bool staleAfterWrite = false;

  int getInfoWrites = 0;

  @override
  int get rxSeq => _rx;

  /// Model a `device_info` that is received *now* (before the probe request) but
  /// only delivered during the write.
  void armStaleDeviceInfo(bool recording) {
    staleDeviceInfo = recording;
    _staleRxSeq = ++_rx;
  }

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
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      getInfoWrites++;
      final stale = staleDeviceInfo;
      if (stale != null) {
        if (staleAfterWrite) {
          Timer.run(() => emitDeviceInfo(stale, rxSeq: _staleRxSeq));
        } else {
          emitDeviceInfo(stale, rxSeq: _staleRxSeq);
        }
      }
      return;
    }
    // Auto-delete is two-phase: ACK the `1A/10` write, then one fresh
    // inventory generation must omit the id.
    if (_isDeleteFrame(frame)) {
      Timer.run(() {
        // A successful delete removes the file from the device inventory
        // before the confirmation list can observe it.
        deviceFiles.remove(_frameFileId(frame));
        emitDeleteAck();
      });
      return;
    }
    if (_isListFrame(frame)) {
      Timer.run(() => emitListPage(Map<int, int>.of(deviceFiles)));
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  int get startCalls =>
      writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())).length;

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  List<int> get deleteTargets => deleteFrames
      .map((f) => f[9] | (f[10] << 8) | (f[11] << 16) | (f[12] << 24))
      .toList();

  int deleteCount(int fileId) =>
      deleteFrames.where((f) => _frameFileId(f) == fileId).length;

  int _frameFileId(List<int> frame) =>
      frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

  /// One complete 1B/0E inventory page from the fake's device inventory.
  void emitListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void emitDeleteAck() {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  void _emit(DecodedPacket packet) {
    if (_packets.isClosed) return;
    _packets.add(packet.withRxSeq(++_rx));
  }

  void emitDeviceInfo(bool recording, {int? rxSeq}) {
    if (_packets.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    final packet = DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: 0x01,
      cmdId: 0x01,
      payload: Uint8List(0),
    );
    if (rxSeq != null) {
      _packets.add(packet.withRxSeq(rxSeq));
    } else {
      _emit(packet);
    }
  }

  void emitRecordStatus(int fileId) {
    // The device's live file is the one it lists; 3 frames in these tests.
    deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x06,
        payload: u32Le(fileId),
      ),
    );
  }

  void emitStatus(int status) {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  void emitFileDone() {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0A,
        payload: Uint8List(0),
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
    _emit(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(0),
      ),
    );
  }
}

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _isDeleteFrame(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

bool _isListFrame(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;
