// Adversarial tests: a recorder that saved without a MAC address can reveal
// its MAC while a Wi-Fi export is running. The transfer stays bound to that
// recorder, its ownership key becomes the canonical MAC key mid-transfer, and
// the files saved by the export must still be owned local copies afterwards.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ScanBle> _bles = <_ScanBle>[];
final List<_FlipWifi> _wifis = <_FlipWifi>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
int _fileIdCounter = 0;
int _caseCounter = 0;

const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';
const String _rawId = 'dev-a';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_owner_flip_');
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
    _controllers.clear();
    _bles.clear();
    _wifis.clear();
    _indexes.clear();
  });

  tearDown(() async {
    for (final c in _controllers) {
      try {
        c.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final w in _wifis) {
      try {
        await w.dispose();
      } catch (_) {}
    }
    _wifis.clear();
    for (final ble in _bles) {
      try {
        await ble.dispose();
      } catch (_) {}
    }
    _bles.clear();
    for (final index in _indexes) {
      try {
        await index.close();
      } catch (_) {}
    }
    _indexes.clear();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test(
    'a file saved by a Wi-Fi transfer stays owned after the recorder reveals '
    'its MAC mid-transfer',
    () async {
      final index = await _loadedIndex();
      // A copy already owned by the raw-id recorder before this session.
      final earlierId = _newFileId();
      final earlierPath = _writeOpus(earlierId, fill: 0x11);
      _recordFile(index, earlierPath, deviceId: _rawId);
      await index.flush();

      final ble = _newBle();
      final id = _newFileId();
      final path = p.join(_exportsDir().path, '$id.opus');
      final entry = OfflineFileEntry(fileId: id, sizeBytes: 20);
      final earlierEntry = OfflineFileEntry(fileId: earlierId, sizeBytes: 20);

      late RecorderController c;
      final wifi = _newWifi(
        onDuringTransfer: () async {
          ble.emitScan([_device(_rawId, mac: _macUpper)]);
          await Future<void>.delayed(Duration.zero);
          await c.settleOwnershipMigrationsForTesting();
          // The recorder's key is now the canonical MAC key and its earlier
          // local copy migrated with it.
          expect(
            await c.localExportCopyProblemForTesting(earlierEntry, earlierPath),
            isNull,
            reason: 'the earlier copy stays owned after the MAC becomes known',
          );
        },
      );
      wifi.rawPaths = [path];
      c = _controller(ble: ble, index: index, wifi: wifi);
      await _until(
        () => c.activeDevice?.id == _rawId,
        reason: 'persisted recorder installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      expect(
        await c.localExportCopyProblemForTesting(earlierEntry, earlierPath),
        isNull,
        reason: 'the raw-id recorder owns its earlier copy at startup',
      );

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
      expect(paths, [path]);
      expect(
        c.wifiExportResultSummary.kind,
        WifiExportResultKind.allSaved,
        reason: 'the transfer verified and saved the file',
      );
      // The same recorder saved this file during the same transfer; it must
      // remain an owned local copy once the recorder is known by its MAC.
      expect(
        index.recordFor(path)?.deviceId,
        _macOwner,
        reason: 'the saved copy is recorded under the recorder MAC owner',
      );
      expect(
        await c.localExportCopyProblemForTesting(entry, path),
        isNull,
        reason: 'the saved copy is an exact owned copy of the recorder',
      );
      expect(c.hasLocalExportCopy(id), isTrue);
    },
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 7000 + _fileIdCounter++;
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

Future<ExportProvenanceIndex> _loadedIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        'export_provenance_${_caseCounter++}.json',
      ),
    ),
  );
  _indexes.add(index);
  await index.load();
  return index;
}

String _writeOpus(int fileId, {int bytes = 160, int fill = 0x11}) {
  final path = p.join(_exportsDir().path, '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill), flush: true);
  return path;
}

void _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: index.allocateIdentity(),
    sourceVersion: 1,
    sourceBytes: fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

RecorderController _controller({
  required _ScanBle ble,
  required ExportProvenanceIndex index,
  required WifiExportService wifi,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    wavConverter: (path) async => path,
    persistedDeviceLoader: () async =>
        (bound: true, device: _device(_rawId), info: null),
  );
  c.autoRealtime = false;
  _controllers.add(c);
  return c;
}

_ScanBle _newBle() {
  final ble = _ScanBle();
  _bles.add(ble);
  return ble;
}

_FlipWifi _newWifi({required Future<void> Function() onDuringTransfer}) {
  final wifi = _FlipWifi(onDuringTransfer: onDuringTransfer);
  _wifis.add(wifi);
  return wifi;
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

/// Fake Wi-Fi service that emits the raw done, runs the pre-teardown hook and
/// returns the committed paths, like the real transfer.
class _FlipWifi extends WifiExportService {
  _FlipWifi({required this.onDuringTransfer})
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final Future<void> Function() onDuringTransfer;
  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  List<String> rawPaths = const [];
  final List<String?> deviceIdsSeen = <String?>[];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  void _emit(ExportProgress p) {
    if (!_progress.isClosed) _progress.add(p);
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _emit(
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
    await onDuringTransfer();
    _emit(const ExportProgress(phase: ExportPhase.done, message: '导出完成'));
    if (beforeTeardown != null) await beforeTeardown(rawPaths);
    return rawPaths;
  }

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
    await super.dispose();
  }
}
