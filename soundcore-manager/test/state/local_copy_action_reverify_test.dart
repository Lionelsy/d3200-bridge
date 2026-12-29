// Action-entry re-verification of local copies: Wi-Fi export targets, BLE
// batch and single downloads, fresh confirmation checks, ownership-only
// verification and the symlink rule.
//
// Every fixture is a private temporary root with in-memory transports; no
// device, socket or fixed port is involved.

import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _TestRoot {
  _TestRoot(this.root);

  final Directory root;

  Directory get exportsDir =>
      Directory(p.join(root.path, AppPaths.appDirName, 'exports'));

  String exportPath(int fileId) => p.join(exportsDir.path, '$fileId.opus');

  File get settingsFile =>
      File(p.join(root.path, AppPaths.appDirName, 'app_settings.json'));

  File get provenanceFile =>
      File(p.join(root.path, AppPaths.appDirName, 'export_provenance.json'));
}

late _TestRoot _root;

Future<_TestRoot> _installTestRoot(String prefix) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  AppPaths.debugRootOverride = root;
  return _TestRoot(root);
}

Future<void> _removeTestRoot(_TestRoot? testRoot) async {
  if (testRoot == null) return;
  if (p.equals(AppPaths.debugRootOverride?.path ?? '', testRoot.root.path)) {
    AppPaths.debugRootOverride = null;
  }
  await _drain(AppSettingsStore.debugDrainPendingWrites());
  await _drain(TranscriptStore.debugDrainPendingWrites());
  await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
  try {
    if (testRoot.root.existsSync()) {
      await testRoot.root.delete(recursive: true);
    }
  } catch (_) {
    // Best effort: a leftover temp directory must never fail a suite.
  }
}

Future<void> _drain(Future<void> pending) async {
  try {
    await pending.timeout(const Duration(seconds: 2));
  } catch (_) {}
}

int _fileIdCounter = 0;

/// A file id well after "now" so timestamp-shaped gates accept it.
int _newFileId() {
  final seconds = DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int fileId, {int units = 20}) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: units);

String _writeOpus(int fileId, {int bytes = 160, int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

void _truncateInPlace(String path, int bytes, {required DateTime modified}) {
  final raf = File(path).openSync(mode: FileMode.append);
  try {
    raf.truncateSync(bytes);
  } finally {
    raf.closeSync();
  }
  File(path).setLastModifiedSync(modified);
}

void _overwriteInPlace(
  String path,
  List<int> bytes, {
  required DateTime modified,
}) {
  File(path).writeAsBytesSync(bytes);
  File(path).setLastModifiedSync(modified);
}

Future<void> _settleStorage(RecorderController c) async {
  await c.refreshLocalStorageUsage();
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

({RecorderController c, _FakeBle ble, _FakeWifi wifi}) _controller({
  _FakeBle? ble,
  _FakeWifi? wifi,
  _FakePull? pull,
  ExportProvenanceIndex? index,
  PersistedDeviceLoader? persistedDeviceLoader,
}) {
  final fakeBle = ble ?? _FakeBle();
  final fakeWifi = wifi ?? _FakeWifi();
  final c = RecorderController(
    loadPersistedState: false,
    ble: fakeBle,
    blePull: pull,
    wifi: fakeWifi,
    exportProvenance: index,
    persistedDeviceLoader: persistedDeviceLoader,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c
    ..connected = true
    ..encryptReady = true
    ..bound = false
    ..autoRealtime = false
    ..phase = AppPhase.ready;
  addTearDown(() async {
    c.dispose();
    await fakeWifi.close();
    await fakeBle.dispose();
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });
  return (c: c, ble: fakeBle, wifi: fakeWifi);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final connectBleFirstText = M.connectBleFirst.text(zh);
  final allExportedText = M.allExported.text(zh);
  final noFilesSelectedText = M.noFilesSelected.text(zh);

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_reverify_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _removeTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    try {
      if (_root.exportsDir.existsSync()) {
        _root.exportsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
    for (final file in [
      _root.provenanceFile,
      File('${_root.provenanceFile.path}.bak'),
      File('${_root.provenanceFile.path}.tmp'),
    ]) {
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
    try {
      if (_root.settingsFile.existsSync()) _root.settingsFile.deleteSync();
    } catch (_) {}
  });

  tearDown(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });

  // RED: a cached-positive target truncated on disk is re-verified when the
  // Wi-Fi export starts, stays a target, and is repaired by the transfer.
  test('Wi-Fi export re-verifies cached-positive targets and repairs a truncated file',
      () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final harness = _controller();
    final c = harness.c;
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
    final preciseBefore = c.localFactsPreciseUpdateCountForTesting;

    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    final endpoint = await c.beginWifiExport();
    expect(
      endpoint,
      isNotNull,
      reason: 'a truncated cached-positive file is still an export target',
    );
    expect(
      c.pendingWifiExportTargetsForTesting.map((f) => f.fileId).toList(),
      [id],
    );
    expect(
      c.localFactsPreciseUpdateCountForTesting - preciseBefore,
      2,
      reason: 'one visited-candidate adopt plus one batch directory refresh',
    );

    harness.wifi.rawPaths = [path];
    harness.wifi.onTransfer = (files) {
      File(path).writeAsBytesSync(List<int>.filled(160, 0x55));
    };
    final saved = await c.continueWifiExport();
    expect(saved, [path]);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.exportedPaths, contains(path));
    // The fake handoff dropped BLE and never reconnected, so the inventory was
    // cleared exactly as in the app during the export; the fresh check is
    // judged against the entry the reconnect's list refresh brings back.
    c.files = [_entry(id)];
    expect(c.hasLocalExportCopyFresh(id), isTrue);
  });

  // RED: the Wi-Fi target selection is re-snapshotted after the fresh pass's
  // first await, and a pass abandoned by dispose returns null with no error.
  test('Wi-Fi re-verification re-snapshots the selection after its await and abandons on dispose',
      () async {
    final ids = [for (var i = 0; i < 13; i++) _newFileId()];
    final first = _controller();
    final c = first.c;
    c.files = [for (final id in ids) _entry(id)];
    c.selectedFileIds.addAll(ids.take(12));

    final pending = c.beginWifiExport();
    c.selectedFileIds.remove(ids[11]);
    c.selectedFileIds.add(ids[12]);
    final endpoint = await pending;
    expect(endpoint, isNotNull);
    final targets =
        c.pendingWifiExportTargetsForTesting.map((f) => f.fileId).toSet();
    expect(targets, {for (var i = 0; i < 11; i++) ids[i], ids[12]});
    expect(targets, isNot(contains(ids[11])));

    final second = _controller();
    final c2 = second.c;
    c2.files = [for (final id in ids) _entry(id)];
    c2.selectedFileIds.addAll(ids.take(12));
    final pending2 = c2.beginWifiExport();
    c2.dispose();
    expect(await pending2, isNull);
    expect(c2.errorMessage, isNull);
    expect(c2.pendingWifiExportTargetsForTesting, isEmpty);
  });

  // RED: a BLE drop or an emptied selection during the fresh pass refuses
  // without exporting; an initial empty selection still targets every file
  // at entry even when a selection appears mid-pass.
  test('a BLE drop or emptied selection during Wi-Fi re-verification refuses without exporting',
      () async {
    final ids = [for (var i = 0; i < 12; i++) _newFileId()];

    final a = _controller();
    a.c.files = [for (final id in ids) _entry(id)];
    a.c.selectedFileIds.addAll(ids);
    final pendingA = a.c.beginWifiExport();
    a.ble.emitConnection(false);
    final endpointA = await pendingA;
    expect(endpointA, isNull);
    expect(a.c.errorMessage, connectBleFirstText);
    expect(a.c.errorMessage, isNot(allExportedText));
    expect(a.c.pendingWifiExportTargetsForTesting, isEmpty);
    expect(a.c.phase, isNot(AppPhase.busy));
    expect(a.wifi.openCalls, 0);

    final b = _controller();
    b.c.files = [for (final id in ids) _entry(id)];
    b.c.selectedFileIds.addAll(ids);
    final pendingB = b.c.beginWifiExport();
    b.c.selectedFileIds.clear();
    final endpointB = await pendingB;
    expect(
      endpointB,
      isNull,
      reason: 'a selection emptied during the pass must not fall back to all',
    );
    expect(b.c.errorMessage, noFilesSelectedText);
    expect(b.c.pendingWifiExportTargetsForTesting, isEmpty);
    expect(b.c.phase, isNot(AppPhase.busy));
    expect(b.wifi.openCalls, 0);

    final d = _controller();
    d.c.files = [for (final id in ids) _entry(id)];
    final pendingD = d.c.beginWifiExport();
    d.c.selectedFileIds.add(ids[5]);
    final endpointD = await pendingD;
    expect(endpointD, isNotNull);
    expect(
      d.c.pendingWifiExportTargetsForTesting.map((f) => f.fileId).toSet(),
      ids.toSet(),
      reason: 'an empty selection at entry targets every file at entry',
    );
  });

  // LOCK: the BLE batch entry re-reads the file and downloads a truncated
  // cached-positive file instead of skipping it.
  test('BLE batch entry downloads a truncated cached-positive file', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final pull = _FakePull();
    pull.onPull = (file) async {
      File(path).writeAsBytesSync(List<int>.filled(160, 0x66));
      return path;
    };
    final c = _controller(pull: pull).c;
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));

    final outcome = await c.downloadFilesOverBle([id]);
    expect(pull.pulledIds, [id]);
    expect(outcome.downloaded, 1);
    expect(outcome.skipped, 0);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingIds, isEmpty);
    expect(c.hasLocalExportCopyFresh(id), isTrue);
  });

  // LOCK: the single-file BLE download never consults the cache and
  // republishes a truncated cached-positive file.
  test('single-file BLE download repairs a truncated cached-positive file',
      () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final pull = _FakePull();
    pull.onPull = (file) async {
      File(path).writeAsBytesSync(List<int>.filled(160, 0x67));
      return path;
    };
    final c = _controller(pull: pull).c;
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));

    await c.downloadFileOverBle(_entry(id));
    expect(pull.pulledIds, [id]);
    expect(File(path).lengthSync(), 160);
    expect(c.hasLocalExportCopyFresh(id), isTrue);
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);
  });

  // LOCK: fresh confirmation checks read the file even while the view still
  // shows the previous verdict.
  test('fresh confirmation checks keep reading the file', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller().c;
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    expect(c.hasLocalExportCopyFresh(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
  });

  // LOCK: facts that disagree with the ownership record only in mtime are
  // proven by one content fingerprint (taken by the catalogue load), later
  // reads need neither a stat nor a fingerprint, and bytes that no longer
  // match make the copy missing at the next background pass while the record
  // stays intact.
  test('cached facts that disagree with the ownership record only in mtime verify content',
      () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final id = _newFileId();
    final path = _root.exportPath(id);
    final pull = _FakePull();
    pull.onPull = (file) async {
      _root.exportsDir.createSync(recursive: true);
      File(path).writeAsBytesSync(List<int>.filled(160, 0x11));
      return path;
    };
    final c = _controller(
      pull: pull,
      index: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    ).c;
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.files = [_entry(id)];
    await c.downloadFileOverBle(_entry(id));
    expect(index.recordsForFileId(id), hasLength(1));
    final before = index.recordsForFileId(id).single;
    expect(before.deviceId, 'recorder-A');
    expect(before.sampleDigest, isNotEmpty);

    File(path).writeAsBytesSync(List<int>.filled(160, 0x11));
    File(path).setLastModifiedSync(DateTime(2020, 1, 2, 12));
    final loadChecks = c.localOwnershipCheckCountForTesting;
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(
      c.localOwnershipCheckCountForTesting - loadChecks,
      1,
      reason: 'the catalogue load proves the file by content once',
    );

    final firstBase = c.localFileStatCountForTesting;
    final firstChecks = c.localOwnershipCheckCountForTesting;
    final first = c.localCopyView();
    expect(first.statusFor(id), LocalCopyStatus.exact);
    expect(
      c.localFileStatCountForTesting - firstBase,
      0,
      reason: 'the content-proven copy needs no stat',
    );
    expect(
      c.localOwnershipCheckCountForTesting - firstChecks,
      0,
      reason: 'and no second fingerprint',
    );
    final secondBase = c.localFileStatCountForTesting;
    final secondChecks = c.localOwnershipCheckCountForTesting;
    final second = c.localCopyView();
    expect(second.statusFor(id), LocalCopyStatus.exact);
    expect(c.localFileStatCountForTesting - secondBase, 0);
    expect(c.localOwnershipCheckCountForTesting - secondChecks, 0);

    _overwriteInPlace(
      path,
      List<int>.filled(160, 0x77),
      modified: DateTime(2020, 1, 3, 12),
    );
    // Like any other in-place replacement this one is reported by the next
    // background pass: the remembered proof covers only the bytes it checked.
    final passChecks = c.localOwnershipCheckCountForTesting;
    await c.reconcileLocalFileFactsForTesting();
    expect(c.localOwnershipCheckCountForTesting - passChecks, 1);
    final thirdBase = c.localFileStatCountForTesting;
    final thirdChecks = c.localOwnershipCheckCountForTesting;
    final third = c.localCopyView();
    expect(third.statusFor(id), LocalCopyStatus.missing);
    expect(c.localFileStatCountForTesting - thirdBase, 0);
    expect(
      c.localOwnershipCheckCountForTesting - thirdChecks,
      0,
      reason: 'a definite mismatch is remembered too',
    );
    expect(index.recordsForFileId(id), hasLength(1));
    expect(index.recordsForFileId(id).single.toJson(), before.toJson());
  });

  // RED: a library whose records differ from its files only in mtime (for
  // example one copied without preserving timestamps) is fingerprinted once
  // per file and record. Rows past one read's verification budget are settled
  // by the background pass instead of staying unknown, the catalogue load
  // settles them before the next read, and later reads answer from memory.
  test('a content-proven copy is remembered and rows past the budget settle',
      () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final ids = [for (var i = 0; i < 300; i++) _newFileId()];
    final paths = <int, String>{};
    _root.exportsDir.createSync(recursive: true);
    for (final id in ids) {
      final path = _writeOpus(id);
      paths[id] = path;
      final fingerprint = LocalFileFingerprint.capture(
        path,
        expectedLength: 160,
      )!;
      index.recordVerified(
        path: path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: index.allocateIdentity(),
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: 'recorder-A',
        bytes: 160,
        modifiedUs: fingerprint.modifiedUs + 1234567,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
    }
    final c = _controller(
      index: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    ).c;
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.files = [for (final id in ids) _entry(id)];
    c.exportedPaths = [for (final id in ids) paths[id]!];
    for (final id in ids) {
      c.localPathsByFileId[id] = paths[id]!;
    }
    int exactCount(LocalCopyView view) => c.files
        .where((file) => view.statusFor(file.fileId) == LocalCopyStatus.exact)
        .length;

    // A catalogue that was never scanned: one read verifies 256 rows from
    // disk and leaves the rest unknown.
    var checks = c.localOwnershipCheckCountForTesting;
    var stats = c.localFileStatCountForTesting;
    final first = c.localCopyView();
    expect(exactCount(first), 256);
    expect(first.unknownCount, 44);
    expect(c.localOwnershipCheckCountForTesting - checks, 256);
    expect(c.localFileStatCountForTesting - stats, 256);

    // The background pass takes the other 44 fingerprints, settles the rows
    // and notifies once.
    var notifies = 0;
    c.addListener(() => notifies++);
    await c.reconcileLocalFileFactsForTesting();
    expect(notifies, 1);
    expect(c.localOwnershipCheckCountForTesting - checks, 300);
    checks = c.localOwnershipCheckCountForTesting;
    stats = c.localFileStatCountForTesting;
    final settled = c.localCopyView();
    expect(exactCount(settled), 300);
    expect(settled.unknownCount, 0);
    expect(c.localOwnershipCheckCountForTesting - checks, 0);
    expect(c.localFileStatCountForTesting - stats, 0);
    expect(c.unexportedFiles, isEmpty);
    await c.reconcileLocalFileFactsForTesting();
    expect(notifies, 1, reason: 'an unchanged pass stays silent');
    expect(c.localOwnershipCheckCountForTesting - checks, 0);

    // New timestamps on disk end every earlier proof; the catalogue load
    // takes the 300 new fingerprints before the next read.
    for (final id in ids) {
      final path = paths[id]!;
      File(path).setLastModifiedSync(
        File(path).lastModifiedSync().add(const Duration(seconds: 2)),
      );
    }
    await c.refreshLocalFiles();
    expect(c.localOwnershipCheckCountForTesting - checks, 300);
    checks = c.localOwnershipCheckCountForTesting;
    stats = c.localFileStatCountForTesting;
    final reloaded = c.localCopyView();
    expect(exactCount(reloaded), 300);
    expect(reloaded.unknownCount, 0);
    expect(c.localOwnershipCheckCountForTesting - checks, 0);
    expect(c.localFileStatCountForTesting - stats, 0);

    // Different bytes of the same length under one path: the earlier proof
    // no longer applies, the definite mismatch is remembered the same way,
    // and the record survives.
    final changedId = ids.first;
    final changedPath = paths[changedId]!;
    final recordBefore = index.recordsForFileId(changedId).single.toJson();
    _overwriteInPlace(
      changedPath,
      List<int>.filled(160, 0x77),
      modified: DateTime(2020, 1, 3, 12),
    );
    await c.reconcileLocalFileFactsForTesting();
    expect(c.localOwnershipCheckCountForTesting - checks, 1);
    checks = c.localOwnershipCheckCountForTesting;
    final changed = c.localCopyView();
    expect(changed.statusFor(changedId), LocalCopyStatus.missing);
    expect(exactCount(changed), 299);
    expect(changed.unknownCount, 0);
    expect(c.localCopyView().statusFor(changedId), LocalCopyStatus.missing);
    expect(
      c.localOwnershipCheckCountForTesting - checks,
      0,
      reason: 'a definite mismatch is not fingerprinted again',
    );
    expect(index.recordsForFileId(changedId).single.toJson(), recordBefore);

    // A replaced record is fingerprinted again before it is trusted: the
    // facts still match, so the read needs the content check but no stat.
    final rerecordedId = ids[1];
    final rerecordedPath = paths[rerecordedId]!;
    final rerecorded = LocalFileFingerprint.capture(
      rerecordedPath,
      expectedLength: 160,
    )!;
    index.recordVerified(
      path: rerecordedPath,
      role: ExportFileRole.opus,
      origin: ExportOrigin.wifi,
      identity: index.recordsForFileId(rerecordedId).single.identity,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: 'recorder-A',
      bytes: 160,
      modifiedUs: rerecorded.modifiedUs + 7654321,
      changedUs: rerecorded.changedUs,
      sampleDigest: rerecorded.sampleDigest,
    );
    checks = c.localOwnershipCheckCountForTesting;
    stats = c.localFileStatCountForTesting;
    expect(c.localCopyView().statusFor(rerecordedId), LocalCopyStatus.exact);
    expect(c.localOwnershipCheckCountForTesting - checks, 1);
    expect(c.localFileStatCountForTesting - stats, 0);
  });

  // RED: a copy that belongs to another recorder is refused for the current
  // one by the record alone. That refusal is not remembered against the
  // owner: once the owner is the current recorder, the same file is proven by
  // its content, and refusing it for the other recorder costs no fingerprint.
  test('a copy refused for another recorder is proven again for its owner',
      () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final id = _newFileId();
    final path = _writeOpus(id);
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: 160,
    )!;
    index.recordVerified(
      path: path,
      role: ExportFileRole.opus,
      origin: ExportOrigin.wifi,
      identity: index.allocateIdentity(),
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: 'recorder-B',
      bytes: 160,
      modifiedUs: fingerprint.modifiedUs + 1234567,
      changedUs: fingerprint.changedUs,
      sampleDigest: fingerprint.sampleDigest,
    );
    final c = _controller(
      index: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    ).c;
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.lastKnownDevice = _device('recorder-B');
    c.files = [_entry(id)];
    c.exportedPaths = [path];
    c.localPathsByFileId[id] = path;

    // A catalogue that was never scanned: the first read verifies the row
    // from the disk and refuses it by the record's device.
    var checks = c.localOwnershipCheckCountForTesting;
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.missing);
    expect(c.localOwnershipCheckCountForTesting - checks, 1);

    // The owner becomes the current recorder. The file still differs from
    // its record in mtime, so it is fingerprinted once and is an exact copy.
    c.activeDevice = _device('recorder-B');
    checks = c.localOwnershipCheckCountForTesting;
    final owned = c.localCopyView();
    expect(owned.statusFor(id), LocalCopyStatus.exact);
    expect(owned.unknownCount, 0);
    expect(c.localOwnershipCheckCountForTesting - checks, 1);
    await c.reconcileLocalFileFactsForTesting();
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
    expect(c.localOwnershipCheckCountForTesting - checks, 1);

    // The same copy is refused again for the other recorder, from memory.
    c.activeDevice = _device('recorder-A');
    checks = c.localOwnershipCheckCountForTesting;
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.missing);
    expect(c.localOwnershipCheckCountForTesting - checks, 0);
  });

  // LOCK: a display read never adopts a non-exact unrecorded file, while the
  // exact sibling for the single settled device is adopted.
  test('a non-exact unrecorded file is never adopted by a display read',
      () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final inexactId = _newFileId();
    final exactId = _newFileId();
    _root.exportsDir.createSync(recursive: true);
    final inexactPath = _writeOpus(inexactId, bytes: 80);
    final exactPath = _writeOpus(exactId, bytes: 160);
    final c = _controller(
      index: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    ).c;
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.files = [_entry(inexactId), _entry(exactId)];
    c.exportedPaths = [inexactPath, exactPath];
    c.localPathsByFileId[inexactId] = inexactPath;
    c.localPathsByFileId[exactId] = exactPath;

    final view = c.localCopyView();
    expect(view.statusFor(inexactId), LocalCopyStatus.missing);
    expect(index.recordsForFileId(inexactId), isEmpty);
    expect(view.statusFor(exactId), LocalCopyStatus.exact);
    expect(index.recordsForFileId(exactId), hasLength(1));
  });

  // RED: a symbolic link to an exact-length regular file is never an exact
  // local copy, even with no active device to bind ownership to.
  test('a symbolic link is never an exact local copy even with no active device',
      () async {
    final id = _newFileId();
    _root.exportsDir.createSync(recursive: true);
    final target = File(p.join(_root.root.path, 'target-$id.bin'));
    target.writeAsBytesSync(List<int>.filled(160, 0x44));
    final linkPath = _root.exportPath(id);
    Link(linkPath).createSync(target.path);
    final c = _controller().c;
    c.files = [_entry(id)];
    c.exportedPaths = [linkPath];
    c.localPathsByFileId[id] = linkPath;

    final view = c.localCopyView();
    expect(view.statusFor(id), LocalCopyStatus.missing);
    expect(view.unknownCount, 0);
    expect(c.hasLocalExportCopyFresh(id), isFalse);
    expect(c.hasLocalExportCopy(id), isFalse);
  });
}

class _FakeBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final StreamController<bool> _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults =>
      const Stream<List<ScannedDevice>>.empty();

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => const Stream<String>.empty();

  @override
  Stream<bool> get adapterOn => const Stream<bool>.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
  }

  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_connection.isClosed) _connection.add(up);
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    if (!_packets.isClosed) await _packets.close();
    if (!_connection.isClosed) await _connection.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi()
      : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  List<String> rawPaths = const [];
  void Function(List<OfflineFileEntry> files)? onTransfer;
  int openCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() async {
    if (!_progress.isClosed) await _progress.close();
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    if (!_progress.isClosed) {
      _progress.add(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          ssid: endpoint.ssid,
          password: endpoint.password,
          endpoint: endpoint,
        ),
      );
    }
    await Future<void>.delayed(Duration.zero);
    if (onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) async {
    onTransfer?.call(files);
    return rawPaths;
  }

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {
    await close();
  }
}

class _FakePull extends BleFilePull {
  _FakePull()
      : super(
          packets: const Stream<DecodedPacket>.empty(),
          write: (_) async {},
          crypto: DeviceCrypto(),
        );

  Future<String> Function(OfflineFileEntry file)? onPull;
  final List<int> pulledIds = <int>[];

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    pulledIds.add(file.fileId);
    final path = await onPull!(file);
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return path;
  }

  @override
  void cancel() {}
}
