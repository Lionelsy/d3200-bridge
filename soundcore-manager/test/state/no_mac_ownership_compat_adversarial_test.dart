// Adversarial tests: a recorder without a usable MAC address keeps its raw
// BLE device id as the whole ownership key. Provenance records, legacy
// adoption, delete claims, take rows and the Wi-Fi resume journal stay on
// that raw id, and a second MAC-less recorder stays strictly isolated.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_SilentBle> _bles = <_SilentBle>[];
final List<WifiExportService> _services = <WifiExportService>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<TakeIdentityStore> _stores = <TakeIdentityStore>[];
int _fileIdCounter = 0;
int _caseCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_no_mac_compat_');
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
    _services.clear();
    _indexes.clear();
    _stores.clear();
  });

  tearDown(() async {
    for (final c in _controllers) {
      try {
        c.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final service in _services) {
      try {
        await service.dispose();
      } catch (_) {}
    }
    _services.clear();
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
    for (final store in _stores) {
      try {
        await store.close();
      } catch (_) {}
    }
    _stores.clear();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('a MAC-less recorder keeps raw-id provenance, journal, take rows and '
      'startup state unchanged', () async {
    const deviceId = 'dev-a';
    final id = _newFileId();
    final path = _writeOpus(id, fill: 0x11);
    final index = await _loadedIndex();
    _recordFile(index, path, deviceId: deviceId);
    await index.flush();

    final store = await _loadedStore();
    const token = 190501;
    store.record(_takeRow(token: token, fileId: id, serial: deviceId));
    await store.flush();

    final journalFile = _journalFile();
    final journalStore = _journalStore(journalFile);
    await journalStore.write(
      WifiExportPlan(
        targetDir: _exportsDir().path,
        items: [WifiExportPlanItem(fileId: _newFileId(), payloadBytes: 160)],
        deviceId: deviceId,
      ),
    );
    final journalBefore = journalFile.readAsBytesSync();

    final wifi = _realWifi(journalStore);
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      wifi: wifi,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device(deviceId), info: null),
    );
    await _until(
      () => c.activeDevice?.id == deviceId,
      reason: 'persisted MAC-less device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await c.refreshPendingWifiExportForTesting();

    expect(
      journalFile.readAsBytesSync(),
      journalBefore,
      reason:
          'no startup migration may rewrite a journal bound to the raw id '
          'of a recorder without a usable MAC',
    );
    expect(_journalOwnerOnDisk(journalFile), deviceId);
    expect(
      c.hasPendingWifiExport,
      isTrue,
      reason: 'the journal bound to the active raw id stays resumable',
    );
    expect(
      index.recordFor(path)?.deviceId,
      deviceId,
      reason: 'the provenance record keeps the raw device id',
    );
    expect(_provenanceOwnerOnDisk(path), deviceId);
    expect(
      store.identityForToken(token)?.deviceSerial,
      deviceId,
      reason: 'the take row keeps the raw device id',
    );
    expect(_takeSerialOnDisk(token), deviceId);
    expect(
      await c.localExportCopyProblemForTesting(
        OfflineFileEntry(fileId: id, sizeBytes: 20),
        path,
      ),
      isNull,
      reason: 'the active raw owner still owns the recorded copy',
    );
  });

  test('a Wi-Fi export on a MAC-less recorder records the raw owner and stays '
      'complete', () async {
    const deviceId = 'dev-a';
    final id = _newFileId();
    final path = p.join(_exportsDir().path, '$id.opus');
    final index = await _loadedIndex();
    final wifi = _FakeWifi(
      onTransfer: () async {
        File(path).writeAsBytesSync(List<int>.filled(160, 0x33), flush: true);
      },
    );
    _services.add(wifi);
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      wifi: wifi,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device(deviceId), info: null),
    );
    await _until(
      () => c.activeDevice?.id == deviceId,
      reason: 'persisted MAC-less device installed',
    );
    await c.settleOwnershipMigrationsForTesting();

    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
    wifi.rawPaths = [path];
    expect(await c.beginWifiExport(), isNotNull);
    await pumpEventQueue();
    final paths = await c.continueWifiExport();
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(paths, [path]);
    expect(
      wifi.deviceIdsSeen,
      everyElement(deviceId),
      reason: 'the transfer binds the raw id as the bound owner',
    );
    expect(c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
    expect(c.wifiExportFileOutcomes, isEmpty);
    expect(c.hasLocalExportCopy(id), isTrue);
    expect(index.recordFor(path)?.deviceId, deviceId);
    expect(_provenanceOwnerOnDisk(path), deviceId);
  });

  test(
    'legacy adoption for a MAC-less recorder uses its raw id and fails closed '
    'when a second recorder is known',
    () async {
      final adoptedId = _newFileId();
      final adoptedPath = _writeOpus(adoptedId, fill: 0x21);
      final index = await _loadedIndex();
      final c = _controller(
        ble: _newBle(),
        index: index,
        persistedDeviceLoader: () async =>
            (bound: false, device: _device('dev-a'), info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-a',
        reason: 'persisted MAC-less device installed',
      );
      await c.settleOwnershipMigrationsForTesting();

      expect(
        await c.localExportCopyProblemForTesting(
          OfflineFileEntry(fileId: adoptedId, sizeBytes: 20),
          adoptedPath,
        ),
        isNull,
        reason: 'the single known MAC-less recorder adopts the exact copy',
      );
      expect(index.recordFor(adoptedPath)?.deviceId, 'dev-a');

      // Two known MAC-less recorders: no adoption for either.
      final otherId = _newFileId();
      final otherPath = _writeOpus(otherId, fill: 0x22);
      final unrecordedId = _newFileId();
      final unrecordedPath = _writeOpus(unrecordedId, fill: 0x23);
      final dual = await _loadedIndex();
      _recordFile(dual, otherPath, deviceId: 'dev-b');
      _recordFile(
        dual,
        _writeOpus(_newFileId(), fill: 0x24),
        deviceId: 'dev-a',
      );
      await dual.flush();
      for (final active in const ['dev-a', 'dev-b']) {
        final cc = _controller(
          ble: _newBle(),
          index: dual,
          persistedDeviceLoader: () async =>
              (bound: false, device: _device(active), info: null),
        );
        await _until(
          () => cc.activeDevice?.id == active,
          reason: 'persisted MAC-less device $active installed',
        );
        await cc.settleOwnershipMigrationsForTesting();
        expect(
          await cc.localExportCopyProblemForTesting(
            OfflineFileEntry(fileId: unrecordedId, sizeBytes: 20),
            unrecordedPath,
          ),
          WifiExportFileStatus.ownershipUnconfirmed,
          reason: 'an unrecorded file is not adopted with two known recorders',
        );
      }
      expect(dual.recordFor(unrecordedPath), isNull);
    },
  );

  test(
    'delete claims on a MAC-less recorder carry its raw id and are dropped for '
    'another recorder',
    () async {
      final c = _controller(
        ble: _newBle(),
        index: await _loadedIndex(),
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        persistedDeviceLoader: () async =>
            (bound: true, device: _device('dev-a'), info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-a',
        reason: 'persisted MAC-less device installed',
      );
      await c.settleOwnershipMigrationsForTesting();

      final queuedId = _newFileId();
      final queuedPath = _writeOpus(queuedId, fill: 0x31);
      final queuedEntry = OfflineFileEntry(fileId: queuedId, sizeBytes: 20);
      final keptId = _newFileId();
      final keptPath = _writeOpus(keptId, fill: 0x32);
      final foreignId = _newFileId();
      final foreignPath = _writeOpus(foreignId, fill: 0x33);

      c
        ..autoDeleteDeviceRecordings = true
        ..files = [
          queuedEntry,
          OfflineFileEntry(fileId: keptId, sizeBytes: 20),
          OfflineFileEntry(fileId: foreignId, sizeBytes: 20),
        ];
      c.seedOfflineDeleteClaimForTesting(
        fileId: queuedId,
        opusPath: queuedPath,
        manifestBytes: queuedEntry.payloadBytes,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: keptId,
        opusPath: keptPath,
        manifestBytes: 160,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: foreignId,
        opusPath: foreignPath,
        manifestBytes: 160,
        deviceId: 'dev-b',
      );
      expect(c.offlineDeleteClaimCount, 3);

      await c.completeOfflineDeleteClaimsForTesting(<int>{queuedId});
      expect(
        c.pendingDeviceDeleteIds,
        contains(queuedId),
        reason: 'the claim seeded without a device id belongs to the raw owner',
      );
      expect(
        c.offlineDeleteClaimCount,
        1,
        reason:
            'the queued claim is consumed, the foreign claim is dropped and '
            'the raw-id claim stays',
      );

      // Another MAC-less recorder must not inherit the remaining claim.
      c.activeDevice = _device('dev-b');
      c.lastKnownDevice = _device('dev-b');
      c.files = [OfflineFileEntry(fileId: keptId, sizeBytes: 20)];
      await c.completeOfflineDeleteClaimsForTesting(<int>{keptId});
      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteIds, isNot(contains(keptId)));
    },
  );

  test(
    'a second MAC-less recorder cannot resume the first recorder journal and '
    'does not own its export',
    () async {
      final id = _newFileId();
      final path = _writeOpus(id, fill: 0x41);
      final index = await _loadedIndex();
      _recordFile(index, path, deviceId: 'dev-a');
      await index.flush();
      final journalFile = _journalFile();
      await _journalStore(journalFile).write(
        WifiExportPlan(
          targetDir: _exportsDir().path,
          items: [WifiExportPlanItem(fileId: _newFileId(), payloadBytes: 160)],
          deviceId: 'dev-a',
        ),
      );
      final journalBefore = journalFile.readAsBytesSync();

      final c = _controller(
        ble: _newBle(),
        index: index,
        wifi: _realWifi(_journalStore(journalFile)),
        persistedDeviceLoader: () async =>
            (bound: true, device: _device('dev-b'), info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-b',
        reason: 'persisted MAC-less device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await c.refreshPendingWifiExportForTesting();

      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'a journal bound to another raw id is not resumable',
      );
      expect(journalFile.readAsBytesSync(), journalBefore);
      expect(_journalOwnerOnDisk(journalFile), 'dev-a');
      expect(
        await c.localExportCopyProblemForTesting(
          OfflineFileEntry(fileId: id, sizeBytes: 20),
          path,
        ),
        WifiExportFileStatus.ownershipUnconfirmed,
        reason: 'another MAC-less recorder never owns the recorded copy',
      );
      expect(c.hasLocalExportCopy(id), isFalse);
    },
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'soundcore Work', rssi: -50);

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

Future<TakeIdentityStore> _loadedStore() async {
  final store = TakeIdentityStore(
    enabled: true,
    debugFile: File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        'take_identity_${_caseCounter++}.json',
      ),
    ),
  );
  _stores.add(store);
  await store.load();
  return store;
}

File _journalFile() =>
    File(p.join(_root.root.path, 'wifi_export_journal_${_caseCounter++}.json'));

WifiExportJournalStore _journalStore(File file) => WifiExportJournalStore(
  resolveFile: () async => file,
  resolveTargetDir: () async => _exportsDir(),
);

WifiExportService _realWifi(WifiExportJournalStore journal) {
  final service = WifiExportService(
    blePackets: const Stream.empty(),
    bleWrite: (_) async {},
    journal: journal,
  );
  _services.add(service);
  return service;
}

_SilentBle _newBle() {
  final ble = _SilentBle();
  _bles.add(ble);
  return ble;
}

RecorderController _controller({
  required _SilentBle ble,
  required ExportProvenanceIndex index,
  WifiExportService? wifi,
  TakeIdentityStore? store,
  Future<OpusSampleVerdict> Function(String path)? opusSampleProbe,
  required PersistedDeviceLoader persistedDeviceLoader,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi,
    exportProvenance: index,
    takeIdentityStore: store,
    audioProfileSink: (_) async {},
    wavConverter: (path) async => path,
    opusSampleProbe: opusSampleProbe,
    persistedDeviceLoader: persistedDeviceLoader,
  );
  c.autoRealtime = false;
  _controllers.add(c);
  return c;
}

String _writeOpus(int fileId, {int bytes = 160, int fill = 0x11}) {
  final path = p.join(_exportsDir().path, '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill), flush: true);
  return path;
}

ExportProvenanceRecord _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.wifi,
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

TakeIdentity _takeRow({
  required int token,
  required int fileId,
  required String serial,
}) {
  final at = DateTime.utc(2026, 1, 1, 12);
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: TakeOwner.app,
    phase: TakePhase.finalized,
    startedAt: at,
    updatedAt: at,
    deviceSerial: serial,
  );
}

Map<String, Object?>? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {}
  return null;
}

String? _provenanceOwnerOnDisk(String path) {
  // The index file name differs per case; scan the app directory instead.
  final dir = Directory(p.join(_root.root.path, AppPaths.appDirName));
  if (!dir.existsSync()) return null;
  final wanted = p.normalize(p.absolute(path));
  final candidates = dir
      .listSync()
      .whereType<File>()
      .where((f) => p.basename(f.path).startsWith('export_provenance_'))
      .toList();
  String? owner;
  for (final file in candidates) {
    final parsed = _readJson(file);
    final records = parsed?['records'];
    if (records is! List) continue;
    for (final entry in records) {
      if (entry is! Map) continue;
      final raw = entry['path'];
      if (raw is String &&
          p.normalize(p.absolute(raw)) == wanted &&
          entry['deviceId'] is String) {
        owner = entry['deviceId'] as String;
      }
    }
  }
  return owner;
}

String? _takeSerialOnDisk(int token) {
  final dir = Directory(p.join(_root.root.path, AppPaths.appDirName));
  if (!dir.existsSync()) return null;
  final candidates = dir
      .listSync()
      .whereType<File>()
      .where((f) => p.basename(f.path).startsWith('take_identity_'))
      .toList();
  String? serial;
  for (final file in candidates) {
    final parsed = _readJson(file);
    final takes = parsed?['takes'];
    if (takes is! List) continue;
    for (final entry in takes) {
      if (entry is! Map) continue;
      if (entry['token'] == token && entry['deviceSerial'] is String) {
        serial = entry['deviceSerial'] as String;
      }
    }
  }
  return serial;
}

String? _journalOwnerOnDisk(File journalFile) =>
    _readJson(journalFile)?['deviceId'] as String?;

class _SilentBle extends FakeBleServiceBase {
  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

/// Fake Wi-Fi service that emits the raw done, runs the beforeTeardown hook
/// and returns the committed paths, like the real transfer.
class _FakeWifi extends WifiExportService {
  _FakeWifi({required this.onTransfer})
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final Future<void> Function() onTransfer;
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
    await onTransfer();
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
