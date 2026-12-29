// The pre-start idle proof snapshots the recorder right after the device
// probe and re-checks it after the delete drain and the journal flush. When
// the same recorder reveals its MAC (same raw device id) in one of those
// windows, its ownership key moves from the raw id to the canonical one. That
// is not a device switch: the start command must still go out.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _rawId = 'dev-a';
const String _macUpper = '00:7F:1D:3E:5B:97';

late AppTestRoot _root;
RecorderController? _controller;
_ProbeBle? _ble;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_start_idle_mac_learn_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
  });

  tearDown(() async {
    _disposeController();
    await _ble?.dispose();
    _ble = null;
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('revealing the recorder MAC during the pre-start drain keeps the idle '
      'proof and sends the start command', () async {
    final id = _newFileId();
    final exports = _root.exportsDir..createSync(recursive: true);
    final opusPath = p.join(exports.path, '$id.opus');
    File(opusPath).writeAsBytesSync(List<int>.filled(160, 0x11), flush: true);

    final ble = _ble = _ProbeBle();
    late RecorderController c;
    ble.onListRequest = () {
      // The recorder re-advertises with its MAC while the pre-start drain
      // waits for the inventory: same raw id, first usable MAC.
      ble.emitScan([_device(_rawId, mac: _macUpper)]);
      unawaited(
        Future<void>.microtask(() async {
          await Future<void>.delayed(Duration.zero);
          await c.settleOwnershipMigrationsForTesting();
        }),
      );
    };
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      audioProfileSink: (_) async {},
      wavConverter: (path) async => path,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device(_rawId), info: null),
      deviceStartProbeTimeout: const Duration(milliseconds: 200),
      deviceDeletePreStartWait: const Duration(milliseconds: 500),
      deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
      fileListQuietWindow: const Duration(milliseconds: 20),
      fileListRunTimeout: const Duration(milliseconds: 100),
    );
    _controller = c;
    c
      ..encryptReady = true
      ..connected = true;
    await _until(
      () => c.activeDevice?.id == _rawId,
      reason: 'persisted recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    expect(c.lastKnownDevice?.macAddress, isNull);
    // A finished take's device file is waiting for its delete; its local
    // copy exists, so the pre-start drain asks for the manifest.
    c.seedPendingDeviceDeleteForTesting(fileId: id, opusPath: opusPath);

    final started = await c.startRecord();
    await c.settleOwnershipMigrationsForTesting();

    expect(
      c.lastKnownDevice?.macAddress,
      _macUpper,
      reason: 'the scan result carrying the MAC was processed',
    );
    expect(
      ble.listRequests,
      greaterThanOrEqualTo(1),
      reason: 'the pre-start drain ran and awaited the inventory',
    );
    expect(
      started,
      isTrue,
      reason:
          'the device is idle and still the same recorder, so the start '
          'goes out (status=${c.statusMessage}, error=${c.errorMessage})',
    );
    expect(
      ble.startCalls,
      1,
      reason: 'exactly one start command reaches the idle recorder',
    );
    expect(c.errorMessage, isNull);
  });
}

void _disposeController() {
  final c = _controller;
  _controller = null;
  if (c == null) return;
  try {
    c.dispose();
  } catch (_) {}
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 7300 + _fileIdCounter++;
}

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
  String? reason,
}) async {
  if (predicate()) return;
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Answers the device probe with "idle" and reports every inventory request.
class _ProbeBle extends FakeBleServiceBase {
  final List<List<int>> writes = <List<int>>[];
  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  void Function()? onListRequest;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  void emitScan(List<ScannedDevice> devices) {
    if (_scanResults.isClosed) return;
    _scanResults.add(devices);
  }

  int get startCalls => _count(DeviceCommands.startRecord());
  int get listRequests =>
      writes.where((f) => f.length >= 8 && f[5] == 0x1B && f[6] == 0x0E).length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.from(frame));
    if (_same(frame, DeviceCommands.getDeviceInfo())) {
      Timer.run(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: _deviceInfoRaw(false),
            statusByte: 1,
            cmdType: 0x01,
            cmdId: 0x01,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (frame.length >= 8 && frame[5] == 0x1B && frame[6] == 0x0E) {
      final hook = onListRequest;
      if (hook != null) Timer.run(hook);
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    if (!_scanResults.isClosed) await _scanResults.close();
  }

  int _count(List<int> frame) =>
      writes.where((written) => _same(written, frame)).length;
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Uint8List _deviceInfoRaw(bool recording) {
  final raw = Uint8List(66);
  raw[9] = 0; // connect status
  raw[10] = 8; // battery bucket
  raw[11] = 1; // charging
  raw[59] = recording ? 1 : 0;
  return raw;
}
