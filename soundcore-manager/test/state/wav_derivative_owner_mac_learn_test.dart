// A recorder bound without a usable MAC address downloads a file over BLE and
// reveals its MAC (same raw device id) while the derived WAV conversion is in
// flight. The source record migrates to the canonical owner; the WAV
// derivative is written afterwards and must carry that same canonical owner,
// otherwise the recorder's own WAV reads as another recorder's copy.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _rawId = 'dev-a';
const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
RecorderController? _controller;
_ScanBle? _ble;
ExportProvenanceIndex? _index;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wav_owner_mac_learn_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
  });

  tearDown(() async {
    _disposeController();
    await _ble?.dispose();
    _ble = null;
    await _index?.close();
    _index = null;
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('a WAV derivative created while the bound recorder reveals its MAC '
      'carries the canonical owner', () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: File(
        p.join(
          _root.root.path,
          AppPaths.appDirName,
          'export_provenance_wav_owner.json',
        ),
      ),
    );
    _index = index;
    await index.load();

    final ble = _ble = _ScanBle();
    final id = _newFileId();
    final opusPath = p.join(_exportsDir().path, '$id.opus');
    final wavPath = p.join(_exportsDir().path, '$id.wav');
    final entry = OfflineFileEntry(fileId: id, sizeBytes: 20);

    late RecorderController c;
    final pull = _ScanPull(
      onPull: (file) async {
        File(opusPath)
            .writeAsBytesSync(List<int>.filled(160, 0x33), flush: true);
      },
    );
    final converter = _MacLearnWavConverter(
      onHeld: () async {
        // The recorder's MAC is revealed while the WAV conversion is in
        // flight (the unit re-advertises under the same raw id).
        ble.emitScan([_device(_rawId, mac: _macUpper)]);
        await Future<void>.delayed(Duration.zero);
        await c.settleOwnershipMigrationsForTesting();
        expect(
          index.recordFor(opusPath)?.deviceId,
          _macOwner,
          reason: 'the source record migrated to the canonical owner',
        );
      },
      wavPath: wavPath,
    );
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      blePull: pull,
      exportProvenance: index,
      audioProfileSink: (_) async {},
      wavConverter: converter.call,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device(_rawId), info: null),
    );
    _controller = c;
    c
      ..autoRealtime = false
      ..autoGenerateWav = true;
    await _until(
      () => c.activeDevice?.id == _rawId,
      reason: 'persisted recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    expect(c.lastKnownDevice?.macAddress, isNull);
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..files = [entry];
    await c.downloadFileOverBle(entry);
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(converter.calls, hasLength(1), reason: 'the conversion ran once');
    expect(File(wavPath).existsSync(), isTrue, reason: 'the WAV exists');
    expect(c.localPathFor(id), wavPath, reason: 'the WAV is preferred');
    expect(index.recordFor(opusPath)?.deviceId, _macOwner);
    expect(
      index.recordFor(wavPath)?.deviceId,
      _macOwner,
      reason:
          'the WAV derivative carries the canonical owner of the recorder '
          'whose MAC was learned during the conversion',
    );
    expect(
      await c.localExportCopyProblemForTesting(entry, wavPath),
      isNull,
      reason: 'the recorder own WAV copy is an owned local copy',
    );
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
  return seconds + 7100 + _fileIdCounter++;
}

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

Directory _exportsDir() => _root.exportsDir..createSync(recursive: true);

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

class _ScanBle extends FakeBleServiceBase {
  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  void emitScan(List<ScannedDevice> devices) {
    if (_scanResults.isClosed) return;
    _scanResults.add(devices);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    if (!_scanResults.isClosed) await _scanResults.close();
  }
}

/// A pull that writes the target itself and returns the raw path, so the
/// controller records the download without a slice transport.
class _ScanPull extends BleFilePull {
  _ScanPull({required this.onPull})
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final Future<void> Function(OfflineFileEntry file) onPull;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    await onPull(file);
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return p.join(_exportsDir().path, '${file.fileId}.opus');
  }

  @override
  void cancel() {}
}

/// A converter that runs [onHeld] while the conversion is in flight and then
/// writes a valid 20 ms WAV.
class _MacLearnWavConverter {
  _MacLearnWavConverter({required this.onHeld, required this.wavPath});

  final Future<void> Function() onHeld;
  final String wavPath;
  final List<String> calls = <String>[];

  Future<String> call(String path) async {
    calls.add(path);
    await onHeld();
    _writeWav(wavPath);
    return wavPath;
  }
}

void _writeWav(String path) {
  const int dataLen = 160; // one 20 ms frame; byteRate 8000 -> 20 ms
  const int byteRate = 8000;
  final header = ByteData(44);
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      header.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataLen, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 4000, Endian.little);
  header.setUint32(28, byteRate, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLen, Endian.little);
  final bytes = <int>[
    ...header.buffer.asUint8List(),
    ...List<int>.filled(dataLen, 0),
  ];
  File(path).writeAsBytesSync(bytes, flush: true);
}
