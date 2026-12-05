// R6 F: the menu-bar `busy` flag is a capability, not a raw phase mirror.
//
// The native menu must allow 开始录音 while the *background auto transfer* is
// running (that work is interruptible), but keep every recording command
// disabled while connecting and during any genuinely blocking busy phase.
// `MenuBarSnapshot.busy` therefore derives from `blocksRecordingControl`, and
// the frozen 25-key JSON keeps its field for the native side.
//
// No device, socket or bridge is touched: `_FakeBle` replaces BleService and
// the real auto-transfer path is driven with synthetic 1B0E/1A08 frames.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late _Ble ble;
  late RecorderController c;
  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('menu_busy_settings_');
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
    directory = await Directory.systemTemp.createTemp('menu_bar_auto_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _Ble();
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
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

  test('F1: menu stays usable while the background auto transfer runs', () async {
    final fileId = _newFileId();
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;

    await c.listFiles();
    await _until(
      () => c.autoTransferActive && c.phase == AppPhase.busy,
      timeout: const Duration(seconds: 5),
      reason: 'auto transfer is running in the busy phase',
    );
    await _until(
      () => ble.pullRequests.isNotEmpty,
      timeout: const Duration(seconds: 5),
      reason: 'the auto-transfer pull is in flight',
    );
    ble.emitFileHead();

    final snapshot = MenuBarSnapshot.fromController(c);
    expect(snapshot.busy, isFalse, reason: 'auto transfer is interruptible');
    expect(snapshot.canStart, isTrue);
    expect(snapshot.toJson()['busy'], isFalse);
    expect(c.blocksRecordingControl, isFalse);
    // B4: the display kind follows the capability flag. The background pass is
    // not a user-visible busy operation, so it must not claim a save/download.
    expect(c.busyKind, isNull);
    expect(snapshot.stateLabel, '已连接');
    expect(snapshot.status, isNull);

    // Let the pull finish so its poll timers stop before teardown.
    for (final seq in const [0, 1, 2]) {
      ble.emitSlice(seq);
    }
    await _until(
      () => !c.autoTransferActive,
      timeout: const Duration(seconds: 5),
      reason: 'auto transfer finished',
    );
  });

  test('F1b: reset is refused while the background auto transfer runs', () async {
    final fileId = _newFileId();
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;

    await c.listFiles();
    await _until(
      () => c.autoTransferActive && c.phase == AppPhase.busy,
      timeout: const Duration(seconds: 5),
      reason: 'auto transfer is running in the busy phase',
    );
    await _until(
      () => ble.pullRequests.isNotEmpty,
      timeout: const Duration(seconds: 5),
      reason: 'the auto-transfer pull is in flight',
    );
    ble.emitFileHead();

    // The transfer owns the link even though it does not block a new take.
    // A factory reset must not share that wire.
    expect(c.autoTransferActive, isTrue);
    expect(c.canResetDevice, isFalse);
    ble.writes.clear();
    await c.resetDevice();
    expect(_resetFrames(ble.writes), isEmpty);
    expect(c.errorMessage, contains('正在自动传输'));

    // Let the pull finish; the destructive action becomes available again.
    for (final seq in const [0, 1, 2]) {
      ble.emitSlice(seq);
    }
    await _until(
      () => !c.autoTransferActive,
      timeout: const Duration(seconds: 5),
      reason: 'auto transfer finished',
    );
    expect(c.canResetDevice, isTrue);
  });

  test('F2: a blocking busy phase still disables 开始录音', () {
    c.phase = AppPhase.busy;

    final snapshot = MenuBarSnapshot.fromController(c);
    expect(c.autoTransferActive, isFalse);
    expect(snapshot.busy, isTrue);
    expect(snapshot.canStart, isFalse);
    expect(snapshot.toJson()['busy'], isTrue);
    expect(c.blocksRecordingControl, isTrue);
    // The generic blocking write is the save window; the state line carries it
    // and the detail line does not repeat it.
    expect(c.busyKind, BusyKind.saving);
    expect(snapshot.stateLabel, '正在保存…');
    expect(snapshot.status, isNull);
  });

  test('F3: connecting is busy and keeps the 25-key JSON frozen', () {
    c.phase = AppPhase.connecting;

    final snapshot = MenuBarSnapshot.fromController(c);
    expect(snapshot.busy, isTrue, reason: 'no take may start mid-handshake');
    expect(snapshot.canStart, isFalse);
    expect(snapshot.stateLabel, '正在连接…');
    expect(c.busyKind, BusyKind.connecting);
    expect(snapshot.status, isNull);

    // Frozen by the native contract: 25 top-level keys in this order.
    expect(snapshot.toJson().keys.toList(), const <String>[
      'connected',
      'bound',
      'scanning',
      'busy',
      'recording',
      'paused',
      'deviceName',
      'micBattery',
      'boxBattery',
      'micCharging',
      'boxCharging',
      'audioProfile',
      'stateLabel',
      'status',
      'error',
      'devices',
      'canStart',
      'canPause',
      'canResume',
      'canStop',
      'canDisconnect',
      'canBind',
      'canUnbind',
      'canScan',
      'canStopScan',
    ]);
    expect(snapshot.toJson()['busy'], isTrue);
  });
}

int _idCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 7000 + _idCounter++;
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
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  List<List<int>> get pullRequests => writes
      .where(
        (frame) =>
            frame.length >= 18 &&
            frame[5] == 0x1A &&
            frame[6] == 0x07 &&
            frame[17] == 0,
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
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

List<List<int>> _resetFrames(List<List<int>> frames) => frames
    .where((frame) => frame.length >= 7 && frame[5] == 0x01 && frame[6] == 0xB8)
    .toList();
