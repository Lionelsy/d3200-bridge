// Cost probe: display and build read paths answer from the prepared local
// facts and the provenance records without extra synchronous file stats.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _rawA = 'dev-a';
const String _macA = '00:7F:1D:3E:5B:97';
const String _ownerA = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<_IdleBle> _bles = <_IdleBle>[];
int _idCounter = 0;
int _indexCounter = 0;

class _Counters {
  _Counters(RecorderController c)
    : fileStat = c.localFileStatCountForTesting,
      dirStat = c.localDirStatCountForTesting,
      wavSync = c.localWavHeaderSyncReadCountForTesting,
      precise = c.localFactsPreciseUpdateCountForTesting,
      reconcile = c.localFactsReconcileCountForTesting;

  final int fileStat;
  final int dirStat;
  final int wavSync;
  final int precise;
  final int reconcile;

  int fileStatSince(RecorderController c) =>
      c.localFileStatCountForTesting - fileStat;
  int dirStatSince(RecorderController c) =>
      c.localDirStatCountForTesting - dirStat;
  int wavSyncSince(RecorderController c) =>
      c.localWavHeaderSyncReadCountForTesting - wavSync;
  int preciseSince(RecorderController c) =>
      c.localFactsPreciseUpdateCountForTesting - precise;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_display_cost_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _tearDownScenario();
  });

  tearDown(() async {
    await _tearDownScenario();
  });

  test(
    'display and build read paths on a recorded library perform no additional '
    'synchronous file stat',
    () async {
      const count = 48;
      final index = ExportProvenanceIndex(
        enabled: true,
        debugFile: File(
          p.join(_root.root.path, 'prov_cost_${_indexCounter++}.json'),
        ),
      );
      _indexes.add(index);
      await index.load();

      final ids = <int>[];
      final entries = <OfflineFileEntry>[];
      final paths = <String>[];
      _root.exportsDir.createSync(recursive: true);
      for (var i = 0; i < count; i++) {
        final id = _newFileId();
        ids.add(id);
        final path = p.join(_root.exportsDir.path, '$id.opus');
        File(path).writeAsBytesSync(List<int>.filled(160, 0x10 + (i % 8)));
        paths.add(path);
        entries.add(OfflineFileEntry(fileId: id, sizeBytes: 20));
        final fp = LocalFileFingerprint.capture(path, expectedLength: 160);
        expect(fp, isNotNull);
        index.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: index.allocateIdentity(),
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _ownerA,
          bytes: 160,
          modifiedUs: fp!.modifiedUs,
          changedUs: fp.changedUs,
          sampleDigest: fp.sampleDigest,
        );
      }

      final ble = _IdleBle();
      _bles.add(ble);
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        exportProvenance: index,
        audioProfileSink: (_) async {},
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        persistedDeviceLoader: () async =>
            (bound: true, device: _device(_rawA, mac: _macA), info: null),
        localStorageRefreshMinInterval: const Duration(hours: 1),
      );
      _controllers.add(c);
      c
        ..autoRealtime = false
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready
        ..files = entries;
      await c.settleOwnershipMigrationsForTesting();
      await c.refreshLocalFiles();
      await c.refreshLocalStorageUsage();
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(c.exportedPaths, hasLength(count));

      final before = _Counters(c);
      final view = c.localCopyView();
      expect(view.missingCount, 0);
      expect(view.statusFor(ids.first), LocalCopyStatus.exact);
      expect(view.statusFor(ids.last), LocalCopyStatus.exact);
      expect(before.fileStatSince(c), 0, reason: 'no synchronous file stats');
      expect(before.wavSyncSince(c), 0, reason: 'no synchronous WAV reads');
      expect(before.preciseSince(c), 0, reason: 'no precise fact updates');
      expect(
        before.dirStatSince(c),
        1,
        reason: 'one directory stamp per read entry, no child stats',
      );

      final unexported = c.unexportedFiles;
      expect(unexported, isEmpty);
      // Every row selected, so the selection read entry decides each row too.
      c.selectedFileIds.addAll(ids);
      final selected = c.selectedUnexportedFiles;
      expect(selected, isEmpty);
      final byId = Map<int, String>.of(c.localPathsByFileId);
      expect(byId, hasLength(count));
      final snapshot = MenuBarSnapshot.fromController(c);
      expect(snapshot.toJson(), hasLength(25));

      expect(before.fileStatSince(c), 0, reason: 'no synchronous file stats');
      expect(before.wavSyncSince(c), 0, reason: 'no synchronous WAV reads');
      expect(before.preciseSince(c), 0, reason: 'no precise fact updates');
      expect(
        before.dirStatSince(c),
        3,
        reason:
            'one directory stamp per read entry (list, unexported, selected), '
            'no child stats',
      );
    },
  );
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 19000 + _idCounter++;
}

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

Future<void> _tearDownScenario() async {
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await ExportProvenanceIndex.debugDrainPendingWrites();
  for (final ble in List<_IdleBle>.of(_bles)) {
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
  try {
    if (_root.exportsDir.existsSync()) {
      _root.exportsDir.deleteSync(recursive: true);
    }
  } catch (_) {}
  await ExportProvenanceIndex.debugDrainPendingWrites();
}

class _IdleBle extends FakeBleServiceBase {
  bool _closed = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
  }
}
