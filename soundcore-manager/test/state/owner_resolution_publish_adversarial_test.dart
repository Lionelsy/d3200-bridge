// Adversarial tests: a transfer captures its owner key at start, and the
// same raw device id can reveal its MAC while the transfer is in flight. The
// resolved owner must be used consistently when a record is written and when
// an existing record of the same recorder is compared.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _rawA = 'dev-a';
const String _macA = '00:7F:1D:3E:5B:97';
const String _ownerA = 'mac:00:7f:1d:3e:5b:97';
const String _ownerB = 'mac:11:22:33:44:55:66';

late Directory _rootDir;
late AppTestRoot _appRoot;
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ScanBle> _bles = <_ScanBle>[];
final List<_SameBytesWifi> _wifis = <_SameBytesWifi>[];
int _idCounter = 0;
int _indexCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _appRoot = await installAppTestRoot('anker_owner_resolution_');
    AppSettingsStore.debugFileOverride = _appRoot.settingsFile;
    _rootDir = await Directory.systemTemp.createTemp('anker_publish_resolve_');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await removeAppTestRoot(_appRoot);
    try {
      if (_rootDir.existsSync()) await _rootDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
    final dir = Directory(p.join(_rootDir.path, 'case_${_idCounter++}'));
    dir.createSync(recursive: true);
    _exportsDir = Directory(p.join(dir.path, 'exports'))
      ..createSync(recursive: true);
  });

  tearDown(() async {
    for (final c in List<RecorderController>.of(_controllers)) {
      _controllers.remove(c);
      try {
        c.dispose();
      } catch (_) {}
    }
    for (final w in List<_SameBytesWifi>.of(_wifis)) {
      _wifis.remove(w);
      try {
        await w.dispose();
      } catch (_) {}
    }
    for (final ble in List<_ScanBle>.of(_bles)) {
      _bles.remove(ble);
      try {
        await ble.dispose();
      } catch (_) {}
    }
    for (final index in List<ExportProvenanceIndex>.of(_indexes)) {
      _indexes.remove(index);
      try {
        await index.close();
      } catch (_) {}
    }
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });

  group('shared publisher owner resolution', () {
    test(
      'a new file published by a raw id whose MAC is known is recorded under '
      'the MAC owner',
      () async {
        final index = await _newIndex();
        final fileId = _newFileId();
        final target = p.join(_exportsDir.path, '$fileId.opus');
        final staged = _write(
          p.join(_exportsDir.path, '$fileId.opus.part'),
          List<int>.filled(160, 0x11),
        );
        final publisher = LocalExportPublisher(
          index: index,
          resolveDeviceId: (id) => id == _rawA ? _ownerA : id,
        );
        final result = await publisher.publish(
          stagedPath: staged,
          targetPath: target,
          expectedBytes: 160,
          origin: ExportOrigin.ble,
          deviceId: _rawA,
          stillValid: () => true,
        );
        expect(result.action, LocalExportPublishAction.created);
        expect(result.record.deviceId, _ownerA);
        expect(index.recordFor(target)?.deviceId, _ownerA);
      },
    );

    test('a shorter copy recorded under a raw id is repaired with its identity '
        'when the raw id resolves to its MAC', () async {
      final index = await _newIndex();
      final fileId = _newFileId();
      final target = _write(
        p.join(_exportsDir.path, '$fileId.opus'),
        List<int>.filled(160, 0x11),
      );
      final old = _record(index, target, deviceId: _rawA);
      final staged = _write(
        p.join(_exportsDir.path, '$fileId.opus.part'),
        List<int>.filled(320, 0x11),
      );
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawA ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _rawA,
        stillValid: () => true,
      );
      expect(
        result.action,
        LocalExportPublishAction.repairedFragment,
        reason: 'the existing 160 bytes are still a prefix of the 320',
      );
      expect(
        result.record.identity,
        old.identity,
        reason: 'the same recorder keeps the recording identity',
      );
      expect(result.record.sourceVersion, old.sourceVersion + 1);
      expect(result.preservedPath, isNull);
      expect(index.recordFor(target)?.deviceId, _ownerA);
      final quarantine = Directory(p.join(_exportsDir.path, '.quarantine'));
      expect(quarantine.existsSync(), isFalse);
    });

    test(
      'an identical copy recorded under a raw id keeps its identity when the '
      'raw id resolves to its MAC',
      () async {
        final index = await _newIndex();
        final fileId = _newFileId();
        final bytes = List<int>.filled(160, 0x11);
        final target = _write(p.join(_exportsDir.path, '$fileId.opus'), bytes);
        final old = _record(index, target, deviceId: _rawA);
        final staged = _write(
          p.join(_exportsDir.path, '$fileId.opus.part'),
          bytes,
        );
        final publisher = LocalExportPublisher(
          index: index,
          resolveDeviceId: (id) => id == _rawA ? _ownerA : id,
        );
        final result = await publisher.publish(
          stagedPath: staged,
          targetPath: target,
          expectedBytes: 160,
          origin: ExportOrigin.wifi,
          deviceId: _rawA,
          stillValid: () => true,
        );
        expect(result.action, LocalExportPublishAction.replacedIdentical);
        expect(
          result.record.identity,
          old.identity,
          reason: 'the same recorder keeps the identity of its own copy',
        );
        expect(index.recordFor(target)?.deviceId, _ownerA);
      },
    );

    test('a MAC revealed while the publisher compares files is used for the '
        'committed record', () async {
      final index = await _newIndex();
      final fileId = _newFileId();
      final bytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(_exportsDir.path, '$fileId.opus'), bytes);
      final staged = _write(
        p.join(_exportsDir.path, '$fileId.opus.part'),
        bytes,
      );
      final map = <String, String>{};
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => map[id] ?? id,
      );
      scheduleMicrotask(() {
        map[_rawA] = _ownerA;
      });
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.wifi,
        deviceId: _rawA,
        stillValid: () => true,
      );
      expect(
        map[_rawA],
        _ownerA,
        reason: 'the MAC was learned while the publish was comparing files',
      );
      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(
        result.record.deviceId,
        _ownerA,
        reason: 'the committed record names the canonical owner',
      );
    });

    test('a raw id that resolves to a MAC never takes the identity of a copy '
        'recorded by another owner', () async {
      final index = await _newIndex();
      final fileId = _newFileId();
      final bytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(_exportsDir.path, '$fileId.opus'), bytes);
      final old = _record(index, target, deviceId: _ownerB);
      final identical = _write(
        p.join(_exportsDir.path, '$fileId.opus.part'),
        bytes,
      );
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawA ? _ownerA : id,
      );
      final replaced = await publisher.publish(
        stagedPath: identical,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.wifi,
        deviceId: _rawA,
        stillValid: () => true,
      );
      expect(replaced.action, LocalExportPublishAction.replacedIdentical);
      expect(replaced.record.identity, isNot(old.identity));
      expect(replaced.record.deviceId, _ownerA);
    });

    test('a shorter copy recorded by another owner is preserved and the '
        'resolved recorder gets a fresh identity', () async {
      final index = await _newIndex();
      final fileId = _newFileId();
      final oldBytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(_exportsDir.path, '$fileId.opus'), oldBytes);
      final old = _record(index, target, deviceId: _ownerB);
      final newBytes = <int>[...oldBytes, ...List<int>.filled(160, 0x22)];
      final staged = _write(
        p.join(_exportsDir.path, '$fileId.opus.part'),
        newBytes,
      );
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawA ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: newBytes.length,
        origin: ExportOrigin.ble,
        deviceId: _rawA,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.record.identity, isNot(old.identity));
      expect(result.record.deviceId, _ownerA);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(File(target).readAsBytesSync(), newBytes);
    });

    test('an unresolved raw id keeps its raw owner and still repairs its own '
        'record', () async {
      final index = await _newIndex();
      final fileId = _newFileId();
      final target = _write(
        p.join(_exportsDir.path, '$fileId.opus'),
        List<int>.filled(160, 0x11),
      );
      final old = _record(index, target, deviceId: _rawA);
      final staged = _write(
        p.join(_exportsDir.path, '$fileId.opus.part'),
        List<int>.filled(320, 0x11),
      );
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _rawA,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, old.identity);
      expect(result.record.deviceId, _rawA);
    });
  });

  test('a re-verification during a MAC reveal keeps the previous identity and '
      'the recording transcript', () async {
    final index = await _newIndex();
    final id = _newFileId();
    final entry = OfflineFileEntry(fileId: id, sizeBytes: 20);
    final path = p.join(_exportsDir.path, '$id.opus');
    // The local copy's bytes differ from the device bytes at the start, so
    // the export includes the file; the recorded digest matches the device
    // bytes the transfer will write back.
    _write(path, List<int>.filled(160, 0x11));
    final deviceBytes = List<int>.filled(160, 0x33);
    final stagedDeviceBytes = _write(
      p.join(_exportsDir.path, 'device-$id.bin'),
      deviceBytes,
    );
    final fp = LocalFileFingerprint.capture(
      stagedDeviceBytes,
      expectedLength: 160,
    );
    expect(fp, isNotNull);
    final oldIdentity = index.allocateIdentity();
    index.recordVerified(
      path: path,
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: oldIdentity,
      sourceVersion: 2,
      sourceBytes: 160,
      deviceId: _rawA,
      bytes: 160,
      modifiedUs: fp!.modifiedUs,
      changedUs: fp.changedUs,
      sampleDigest: fp.sampleDigest,
    );

    final held = Completer<PersistedDeviceState>();
    final ble = _ScanBle();
    _bles.add(ble);
    late RecorderController c;
    final wifi = _SameBytesWifi(
      onDuringTransfer: () async {
        ble.emitScan([_device(_rawA, mac: _macA)]);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          c.devices.any((d) => d.id == _rawA && d.macAddress == _macA),
          isTrue,
          reason: 'the scan advertisement revealed the MAC',
        );
      },
      payloadBytes: deviceBytes.length,
      fill: 0x33,
    );
    _wifis.add(wifi);
    wifi.rawPaths = [path];
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      exportProvenance: index,
      audioProfileSink: (_) async {},
      wavConverter: (path) async => path,
      persistedDeviceLoader: () => held.future,
    );
    _controllers.add(c);
    c
      ..autoRealtime = false
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..bound = true
      ..lastKnownDevice = _device(_rawA)
      ..activeDevice = _device(_rawA)
      ..files = [entry]
      ..exportedPaths = [path];
    c.localPathsByFileId[id] = path;
    c.transcriptsByFileId[id] = 'old transcript';

    expect(await c.beginWifiExport(), isNotNull);
    await pumpEventQueue();
    final paths = await c.continueWifiExport();
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(paths, [path]);
    expect(c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
    final after = index.recordFor(path);
    expect(after, isNotNull);
    expect(after!.deviceId, _ownerA);
    expect(
      c.transcriptsByFileId[id],
      'old transcript',
      reason:
          'the recording transcript is not evicted by a same-owner '
          're-verification',
    );
    expect(
      after.identity,
      oldIdentity,
      reason: 'the same recorder keeps the identity of its recording',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

Directory _exportsDir = Directory.systemTemp;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 14000 + _idCounter++;
}

Future<ExportProvenanceIndex> _newIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(p.join(_rootDir.path, 'prov_${_indexCounter++}.json')),
  );
  _indexes.add(index);
  await index.load();
  return index;
}

String _write(String path, List<int> bytes) {
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(bytes, flush: true);
  return path;
}

ExportProvenanceRecord _record(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
}) {
  final fp = LocalFileFingerprint.capture(
    path,
    expectedLength: File(path).lengthSync(),
  );
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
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

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

class _ScanBle extends FakeBleServiceBase {
  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  void emitScan(List<ScannedDevice> devices) {
    if (!_scanResults.isClosed) _scanResults.add(devices);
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

/// Fake Wi-Fi service that writes the device bytes itself and runs the
/// pre-teardown hook like the real transfer.
class _SameBytesWifi extends WifiExportService {
  _SameBytesWifi({
    required this.onDuringTransfer,
    required this.payloadBytes,
    required this.fill,
  }) : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final Future<void> Function() onDuringTransfer;
  final int payloadBytes;
  final int fill;
  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  List<String> rawPaths = const [];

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
        message: '…',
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
    for (final path in rawPaths) {
      File(path)
          .writeAsBytesSync(List<int>.filled(payloadBytes, fill), flush: true);
    }
    await onDuringTransfer();
    _emit(const ExportProgress(phase: ExportPhase.done, message: '…'));
    if (beforeTeardown != null) await beforeTeardown(rawPaths);
    return rawPaths;
  }

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
    await super.dispose();
  }
}
