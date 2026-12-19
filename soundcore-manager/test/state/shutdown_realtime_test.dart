// Shutdown must finalize the live BLE export *before* the link drops.
//
// `RecorderController.forceDisconnect()` is the shutdown disconnect wired in
// `main.dart` (`RecorderShutdownTarget(disconnect: controller.forceDisconnect)`).
// It awaits `RealtimeBleStream.stop()` so the mirror is flushed and closed while
// the connection still exists. `_FakeBle.disconnect()` records the controller's
// realtime state and the mirror length at the exact moment the link is torn
// down, which is the ordering contract this file pins.
//
// No device, socket or bridge is touched: the real `RealtimeBleStream` is driven
// with synthetic 1A06/1A08 frames through a fake BleService.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late _FakeBle ble;
  late RecorderController c;
  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('shutdown_settings_');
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
    directory = await Directory.systemTemp.createTemp('shutdown_realtime_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _FakeBle();
    c = RecorderController(
      loadPersistedState: false,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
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
      fileListQuietWindow: const Duration(milliseconds: 20),
    )
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
    ble.controller = c;
  });

  tearDown(() async {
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

  test(
    'forceDisconnect flushes and closes the live export before BLE disconnect',
    () async {
      // `_finalizeOnce` logs only *after* `await sink.flush(); await
      // sink.close()`, so "the finalize line exists before disconnect()" is a
      // direct ordering proof of the flush/close contract.
      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);
      ble.logSink = logs;

      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId);
      final path = c.localPathFor(fileId);
      expect(path, isNotNull, reason: 'the live mirror was registered');
      final livePath = path!;
      // `bytesReceived` advances when the slice reaches the stream; the
      // IOSink writes asynchronously, so give the mirror a bounded window to
      // reach the same length instead of sampling it in the same turn.
      await _until(
        () => File(livePath).existsSync() && File(livePath).lengthSync() == 480,
        reason: 'the live mirror reached 480 bytes before disconnect',
      );
      expect(File(livePath).lengthSync(), 480);

      await c.forceDisconnect();

      final at = ble.atDisconnect;
      expect(at, isNotNull, reason: 'BLE disconnect was called');
      expect(at!.realtime.bytesReceived, 480);
      expect(
        at.fileLength,
        480,
        reason: 'flush()/close() completed before BLE disconnect',
      );
      final stopsAtDisconnect = at.logs
          .where((line) => line.contains('finalize reason=stop'))
          .toList();
      expect(
        stopsAtDisconnect,
        hasLength(1),
        reason: 'RealtimeBleStream.stop() completed before BLE disconnect',
      );
      expect(stopsAtDisconnect.single, contains('bytes=480'));
      expect(ble.disconnectCalls, 1);

      expect(c.connected, isFalse);
      expect(c.recording, isFalse);
      expect(c.realtimeState.active, isFalse);
      expect(File(livePath).lengthSync(), 480);

      // A `stop` finalize is not a 1A0A `done`: auto-delete must not queue a delete.
      expect(c.pendingDeviceDeleteCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(ble.deleteFrames, isEmpty, reason: '0 次 1A/10');
    },
  );

  test('concurrent shutdown disconnects share one realtime finalize', () async {
    final fileId = _newFileId();
    await _beginLiveTake(c, ble, fileId);
    final path = c.localPathFor(fileId)!;

    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    // Both callers enter the teardown before either reaches the realtime stop:
    // they suspend on the earlier awaits, then the second one finds the shared
    // in-flight stop.
    final first = c.forceDisconnect();
    final second = c.forceDisconnect();
    await Future.wait(<Future<void>>[first, second]);

    expect(ble.disconnectCalls, 2, reason: 'each caller still tears down BLE');
    expect(
      logs.where((line) => line.contains('finalize reason=stop')),
      hasLength(1),
      reason: 'the live export is finalized exactly once',
    );
    expect(File(path).lengthSync(), 480);
    expect(c.recording, isFalse);
    expect(c.pendingDeviceDeleteCount, 0);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble.deleteFrames, isEmpty);
  });

  test('a repeated forceDisconnect leaves the closed export untouched', () async {
    final fileId = _newFileId();
    await _beginLiveTake(c, ble, fileId);
    final path = c.localPathFor(fileId)!;

    await c.forceDisconnect();
    await c.forceDisconnect();

    expect(ble.disconnectCalls, 2);
    expect(File(path).lengthSync(), 480, reason: 'no re-open/truncate');
    expect(c.recording, isFalse);
    expect(c.realtimeState.active, isFalse);
    expect(c.pendingDeviceDeleteCount, 0);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble.deleteFrames, isEmpty);
  });
}

// ── take helpers ─────────────────────────────────────────────────────────

/// App start → clean probe → 1A06 → 3 slices (480 B) while still recording.
Future<void> _beginLiveTake(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  expect(ble.startCalls, 1, reason: 'App start after a clean probe');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime stream for $fileId',
  );
  for (final seq in const [0, 1, 2]) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == 480,
    reason: 'bytesReceived == 480',
  );
}

int _idCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _idCounter++;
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

class _DisconnectSnapshot {
  const _DisconnectSnapshot({
    required this.realtime,
    required this.fileLength,
    required this.logs,
  });

  final RealtimeStreamState realtime;
  final int fileLength;

  /// Debug lines captured by the test at the moment `disconnect()` ran.
  final List<String> logs;
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];
  bool connectedFlag = true;
  bool? deviceInfoRecording = false;
  RecorderController? controller;
  int disconnectCalls = 0;
  _DisconnectSnapshot? atDisconnect;
  List<String>? logSink;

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
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The probe is armed only after this write completes.
        Timer.run(() => emitDeviceInfo(recording));
      }
    }
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    final snapshotController = controller;
    if (snapshotController != null) {
      final state = snapshotController.realtimeState;
      var length = -1;
      final path = state.path;
      if (path != null) {
        try {
          length = File(path).lengthSync();
        } catch (_) {}
      }
      atDisconnect ??= _DisconnectSnapshot(
        realtime: state,
        fileLength: length,
        logs: List<String>.of(logSink ?? const <String>[]),
      );
    }
    connectedFlag = false;
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  int get startCalls =>
      writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())).length;

  List<List<int>> get deleteFrames => writes.where(_isDelete).toList();

  void emitDeviceInfo(bool recording) {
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

  void emitRecordStatus(int fileId) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x06,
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
}

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
