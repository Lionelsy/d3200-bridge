// A recorder bound without a usable MAC address exports a recording over
// Wi-Fi and reveals its MAC (same raw device id) while the WAV conversion
// started by the result handler is in flight. The converted WAV belongs to the
// same recorder and must be kept as the saved copy, not deleted and reported
// as a failed conversion.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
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
_Wifi? _wifi;
ExportProvenanceIndex? _index;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_wav_owner_mac_learn_');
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
    await _wifi?.dispose();
    _wifi = null;
    await _ble?.dispose();
    _ble = null;
    await _index?.close();
    _index = null;
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('a Wi-Fi export keeps its WAV derivative when the recorder reveals its '
      'MAC during the conversion', () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: File(
        p.join(
          _root.root.path,
          AppPaths.appDirName,
          'export_provenance_wifi_wav_owner.json',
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
    final wifi = _wifi = _Wifi(rawPaths: [opusPath]);
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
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
    expect(await c.beginWifiExport(), isNotNull);
    await pumpEventQueue();
    final paths = await c.continueWifiExport();
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(wifi.deviceIdsSeen, [_rawId]);
    expect(converter.calls, hasLength(1), reason: 'the conversion ran once');
    expect(
      File(wavPath).existsSync(),
      isTrue,
      reason: 'the correctly converted WAV is kept',
    );
    expect(paths, [
      wavPath,
    ], reason: 'the converted WAV proves the recording and is the saved copy');
    expect(
      index.recordFor(opusPath)?.deviceId,
      _macOwner,
      reason: 'the source record names the canonical owner',
    );
    expect(
      index.recordFor(wavPath)?.deviceId,
      _macOwner,
      reason: 'the WAV derivative names the canonical owner',
    );
    expect(c.wifiExportFileOutcomes, isEmpty);
    expect(c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
    expect(
      c.wifiExportResultSummary.counts,
      isNot(contains(WifiExportFileStatus.wavConversionFailed)),
      reason: 'no WAV conversion failure is reported',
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

/// A Wi-Fi link that writes the raw file itself, reports the transfer as done
/// and runs the verification hook before the teardown.
class _Wifi extends WifiExportService {
  _Wifi({required this.rawPaths})
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final List<String> rawPaths;
  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  final List<String?> deviceIdsSeen = <String?>[];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
      ),
    );
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) async {
    deviceIdsSeen.add(deviceId);
    for (final path in rawPaths) {
      File(path).writeAsBytesSync(
        List<int>.filled(files.first.payloadBytes, 0x33),
        flush: true,
      );
    }
    _progress.add(
      const ExportProgress(phase: ExportPhase.done, message: '导出完成'),
    );
    if (beforeTeardown != null) await beforeTeardown(rawPaths);
    return rawPaths;
  }

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
    await super.dispose();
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
