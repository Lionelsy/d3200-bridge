// Controller-level facts index behaviour: in-place changes, reconciliation,
// cached facts and the bounded synchronous read path.
//
// Every fixture is a private temporary root with in-memory transports; no
// device, socket or fixed port is involved. Timings are printed for the
// record, never asserted.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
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
  _chmodSync(testRoot.exportsDir, '755');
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

bool _chmodSync(Directory dir, String mode) {
  if (!dir.existsSync()) return false;
  return Process.runSync('/bin/chmod', [mode, dir.path]).exitCode == 0;
}

List<File> _provenanceSidecars() => [
  _root.provenanceFile,
  File('${_root.provenanceFile.path}.bak'),
  File('${_root.provenanceFile.path}.tmp'),
  File('${_root.provenanceFile.path}.corrupt'),
  File('${_root.provenanceFile.path}.bak.corrupt'),
];

class _Counters {
  _Counters(RecorderController c)
      : fileStat = c.localFileStatCountForTesting,
        dirStat = c.localDirStatCountForTesting,
        list = c.exportDirectoryListCountForTesting,
        probes = c.localFileFactsProbeCountForTesting,
        wavSync = c.localWavHeaderSyncReadCountForTesting,
        precise = c.localFactsPreciseUpdateCountForTesting,
        reconcile = c.localFactsReconcileCountForTesting;

  final int fileStat;
  final int dirStat;
  final int list;
  final int probes;
  final int wavSync;
  final int precise;
  final int reconcile;

  int fileStatSince(RecorderController c) =>
      c.localFileStatCountForTesting - fileStat;
  int dirStatSince(RecorderController c) =>
      c.localDirStatCountForTesting - dirStat;
  int listSince(RecorderController c) =>
      c.exportDirectoryListCountForTesting - list;
  int probesSince(RecorderController c) =>
      c.localFileFactsProbeCountForTesting - probes;
  int wavSyncSince(RecorderController c) =>
      c.localWavHeaderSyncReadCountForTesting - wavSync;
  int preciseSince(RecorderController c) =>
      c.localFactsPreciseUpdateCountForTesting - precise;
  int reconcileSince(RecorderController c) =>
      c.localFactsReconcileCountForTesting - reconcile;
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

String _writeOpus(
  int fileId, {
  int bytes = 160,
  int fill = 0x11,
  String? name,
}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, name ?? '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

void _writeAt(String path, List<int> bytes, {DateTime? modified}) {
  final file = File(path)..writeAsBytesSync(bytes);
  if (modified != null) file.setLastModifiedSync(modified);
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

Uint8List _wavForOpusFrames(int frames) {
  const headerBytes = 44;
  const pcmPerFrame = 1920;
  final pcmBytes = frames * pcmPerFrame;
  final data = ByteData(headerBytes + pcmBytes);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcmBytes, Endian.little);
  return data.buffer.asUint8List();
}

Future<void> _settleStorage(RecorderController c) async {
  await c.refreshLocalStorageUsage();
}

Future<bool> _completes(
  Completer<void> completer, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  try {
    await completer.future.timeout(timeout);
    return true;
  } on TimeoutException {
    return false;
  }
}

Future<bool> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
  String reason = 'condition',
}) async {
  if (!await _waitFor(predicate, timeout: timeout)) {
    fail('timed out waiting for $reason');
  }
}

int _countStatus(
  LocalCopyView view,
  Iterable<OfflineFileEntry> files,
  LocalCopyStatus status,
) {
  var count = 0;
  for (final file in files) {
    if (view.statusFor(file.fileId) == status) count++;
  }
  return count;
}

RecorderController _controller({
  _FakeBle? ble,
  _FakePull? pull,
  DateTime Function()? clock,
  Future<void> Function()? localFactsScanHook,
  PersistedDeviceLoader? persistedDeviceLoader,
  ExportProvenanceIndex? exportProvenance,
  bool load = false,
}) {
  final fakeBle = ble ?? _FakeBle();
  final c = RecorderController(
    loadPersistedState: load,
    ble: fakeBle,
    blePull: pull,
    audioProfileSink: (_) async {},
    clock: clock,
    localFactsScanHook: localFactsScanHook,
    persistedDeviceLoader: persistedDeviceLoader,
    exportProvenance: exportProvenance,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  c.bound = false;
  if (!load) {
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
  }
  addTearDown(() async {
    c.dispose();
    await fakeBle.dispose();
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_file_facts_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _removeTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    _chmodSync(_root.exportsDir, '755');
    try {
      if (_root.exportsDir.existsSync()) {
        _root.exportsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
    for (final file in _provenanceSidecars()) {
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

  // RED: a file truncated in place keeps its cached 160-byte facts until a
  // reconciliation pass re-reads it; that pass reports the row missing and
  // notifies exactly once.
  test('in-place truncation is reported after reconciliation', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    var notifies = 0;
    c.addListener(() => notifies++);
    final beforeTruncate = _root.exportsDir.statSync();
    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    final afterTruncate = _root.exportsDir.statSync();
    expect(
      afterTruncate.modified,
      beforeTruncate.modified,
      reason: 'truncation must not change the directory stamp',
    );
    expect(
      afterTruncate.changed,
      beforeTruncate.changed,
      reason: 'truncation must not change the directory stamp',
    );
    // The cached verdict may still be shown before the pass runs.
    c.localCopyView();

    await c.reconcileLocalFileFactsForTesting();
    final view = c.localCopyView();
    expect(view.statusFor(id), LocalCopyStatus.missing);
    expect(c.unexportedFiles.map((f) => f.fileId).toList(), [id]);
    expect(notifies, 1);
  });

  // RED: a same-name replacement at a shorter or equal length voids the
  // cached copy only after reconciliation, and never rewrites provenance.
  test('same-name replacement of shorter or equal length removes the copy',
      () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final id1 = _newFileId();
    final id2 = _newFileId();
    final pulls = <int>[];
    final pull = _FakePull();
    pull.onPull = (file) async {
      pulls.add(file.fileId);
      final path = _root.exportPath(file.fileId);
      _root.exportsDir.createSync(recursive: true);
      File(path).writeAsBytesSync(
        List<int>.filled(160, 0x31 + pulls.length),
      );
      return path;
    };
    final c = _controller(
      pull: pull,
      exportProvenance: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.files = [_entry(id1), _entry(id2)];
    await c.downloadFileOverBle(_entry(id1));
    await c.downloadFileOverBle(_entry(id2));
    expect(pulls, [id1, id2]);
    expect(index.recordsForFileId(id1), hasLength(1));
    expect(index.recordsForFileId(id2), hasLength(1));

    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id1), LocalCopyStatus.exact);
    expect(c.localCopyView().statusFor(id2), LocalCopyStatus.exact);
    final before1 = index.recordsForFileId(id1).single.toJson();
    final before2 = index.recordsForFileId(id2).single.toJson();

    final p1 = _root.exportPath(id1);
    final p2 = _root.exportPath(id2);
    final replacedAt = DateTime(2020, 1, 3, 12);
    _truncateInPlace(p1, 80, modified: replacedAt);
    _overwriteInPlace(p2, List<int>.filled(160, 0x77), modified: replacedAt);

    await c.reconcileLocalFileFactsForTesting();
    final view = c.localCopyView();
    expect(view.statusFor(id1), LocalCopyStatus.missing);
    expect(view.statusFor(id2), LocalCopyStatus.missing);
    expect(c.hasLocalExportCopyFresh(id1), isFalse);
    expect(c.hasLocalExportCopyFresh(id2), isFalse);
    expect(
      index.recordsForFileId(id1).single.toJson(),
      before1,
      reason: 'a reconciliation pass never rewrites a provenance record',
    );
    expect(
      index.recordsForFileId(id2).single.toJson(),
      before2,
      reason: 'a reconciliation pass never rewrites a provenance record',
    );
  });

  // LOCK: external create and delete of the canonical file flip the next
  // read entry between missing and exact.
  test('directory entry changes are reflected by the next read entry',
      () async {
    final id = _newFileId();
    final path = _root.exportPath(id);
    final c = _controller();
    c.files = [_entry(id)];
    c.exportedPaths = [path];
    c.localPathsByFileId[id] = path;

    var unexported = c.unexportedFiles;
    var view = c.localCopyView();
    expect(unexported.map((f) => f.fileId), contains(id));
    expect(view.statusFor(id), LocalCopyStatus.missing);

    _root.exportsDir.createSync(recursive: true);
    _writeAt(path, List<int>.filled(160, 0x21));
    unexported = c.unexportedFiles;
    view = c.localCopyView();
    expect(unexported, isEmpty);
    expect(view.statusFor(id), LocalCopyStatus.exact);

    File(path).deleteSync();
    unexported = c.unexportedFiles;
    view = c.localCopyView();
    expect(unexported.map((f) => f.fileId), contains(id));
    expect(view.statusFor(id), LocalCopyStatus.missing);

    _writeAt(path, List<int>.filled(160, 0x22));
    unexported = c.unexportedFiles;
    view = c.localCopyView();
    expect(unexported, isEmpty);
    expect(view.statusFor(id), LocalCopyStatus.exact);
  });

  // RED: one reconciliation notifies at most once, and only when a shown
  // fact changed; an unchanged scan stays silent.
  test('reconciliation notifies at most once and only when a shown fact changed',
      () async {
    final now = DateTime(2026, 1, 1, 12);
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller(clock: () => now);
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);

    var notifies = 0;
    c.addListener(() => notifies++);
    final counts = _Counters(c);
    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    await c.reconcileLocalFileFactsForTesting();
    expect(notifies, 1, reason: 'a changed shown fact notifies once');
    expect(counts.reconcileSince(c), 1);

    await c.reconcileLocalFileFactsForTesting();
    expect(notifies, 1, reason: 'an unchanged pass does not notify');
    expect(counts.reconcileSince(c), 2);

    final view = c.localCopyView();
    expect(view.statusFor(id), LocalCopyStatus.missing);
    await c.reconcileLocalFileFactsForTesting();
    expect(
      notifies,
      1,
      reason: 'a pass after a missing read does not notify again',
    );

    final second = _controller(clock: () => now);
    second.files = [_entry(id)];
    await second.refreshLocalFiles();
    await _settleStorage(second);
    var secondNotifies = 0;
    second.addListener(() => secondNotifies++);
    await second.reconcileLocalFileFactsForTesting();
    expect(
      secondNotifies,
      0,
      reason: 'a load that already published the same facts stays silent',
    );
  });

  // RED: a reconciliation scan that started before a precise update (here a
  // verified download) must not overwrite it with the older listing.
  test('a scan result older than a precise update cannot overwrite it',
      () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    Completer<void>? gate;
    Completer<void>? entered;
    final pull = _FakePull();
    pull.onPull = (file) async {
      _writeAt(
        path,
        List<int>.filled(320, 0x22),
        modified: DateTime(2020, 2, 2, 12),
      );
      return path;
    };
    final c = _controller(
      pull: pull,
      localFactsScanHook: () async {
        final current = gate;
        if (current == null) return;
        entered?.complete();
        await current.future;
      },
    );
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    final myGate = Completer<void>();
    final myEntered = Completer<void>();
    gate = myGate;
    entered = myEntered;
    final pending = c.reconcileLocalFileFactsForTesting();
    expect(
      await _completes(myEntered, timeout: const Duration(seconds: 2)),
      isTrue,
      reason: 'the reconciliation pass must enter the scan hook',
    );

    final grown = _entry(id, units: 40);
    c.files = [grown];
    await c.downloadFileOverBle(grown);
    expect(File(path).lengthSync(), 320);

    myGate.complete();
    await pending;

    final counts = _Counters(c);
    final view = c.localCopyView();
    expect(view.statusFor(id), LocalCopyStatus.exact);
    expect(
      counts.fileStatSince(c),
      0,
      reason: 'the precise update must win over the older scan',
    );
    expect(counts.dirStatSince(c), 1);
    expect(counts.listSince(c), 0);
    expect(c.hasLocalExportCopyFresh(id), isTrue);
  });

  // RED: an older scan finishing after a newer publish (a manual refresh)
  // must not republish its stale facts.
  test('an older scan cannot overwrite a newer scan\'s publish', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    Completer<void>? gate;
    Completer<void>? entered;
    final c = _controller(
      localFactsScanHook: () async {
        final current = gate;
        if (current == null) return;
        entered?.complete();
        await current.future;
      },
    );
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    final myGate = Completer<void>();
    final myEntered = Completer<void>();
    gate = myGate;
    entered = myEntered;
    final pending = c.reconcileLocalFileFactsForTesting();
    expect(
      await _completes(myEntered, timeout: const Duration(seconds: 2)),
      isTrue,
      reason: 'the reconciliation pass must enter the scan hook',
    );

    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    await c.refreshLocalFiles();
    await _settleStorage(c);

    myGate.complete();
    await pending;
    await _settleStorage(c);

    final view = c.localCopyView();
    expect(
      view.statusFor(id),
      LocalCopyStatus.missing,
      reason: 'the newer publish keeps its 80-byte facts',
    );
    expect(c.hasLocalExportCopyFresh(id), isFalse);
  });

  // RED: a precise publish that touches the directory during a scan makes
  // the scan's snapshot a non-full listing, so an absent catalogue row is
  // verified instead of being trusted as missing.
  test(
      'a precise publish during a scan never marks a changed directory as a full listing',
      () async {
    final id1 = _newFileId();
    final id2 = _newFileId();
    final id3 = _newFileId();
    final p1 = _writeOpus(id1);
    final p2 = _writeOpus(id2);
    final p3 = _root.exportPath(id3);
    Completer<void>? gate;
    Completer<void>? entered;
    final c = _controller(
      localFactsScanHook: () async {
        final current = gate;
        if (current == null) return;
        entered?.complete();
        await current.future;
      },
    );
    c.files = [_entry(id1), _entry(id2), _entry(id3)];
    c.exportedPaths = [p1, p2, p3];
    c.localPathsByFileId[id1] = p1;
    c.localPathsByFileId[id2] = p2;
    c.localPathsByFileId[id3] = p3;
    await c.refreshLocalFiles();
    await _settleStorage(c);
    // The load keeps only existing paths; restore the absent catalogue row so
    // the reconciliation scan sees it as known but absent.
    c.exportedPaths = [...c.exportedPaths, p3];
    c.localPathsByFileId[id3] = p3;

    final myGate = Completer<void>();
    final myEntered = Completer<void>();
    gate = myGate;
    entered = myEntered;
    final pending = c.reconcileLocalFileFactsForTesting();
    expect(
      await _completes(myEntered, timeout: const Duration(seconds: 2)),
      isTrue,
      reason: 'the reconciliation pass must enter the scan hook',
    );

    final deleted = await c.deleteLocalExports([p2]);
    expect(deleted.deleted, 1);
    _writeAt(p3, List<int>.filled(160, 0x33));

    myGate.complete();
    await pending;
    await _settleStorage(c);

    final counts = _Counters(c);
    final view = c.localCopyView();
    expect(view.statusFor(id1), LocalCopyStatus.exact);
    expect(
      view.statusFor(id3),
      LocalCopyStatus.exact,
      reason: 'the absent row is verified in the changed directory',
    );
    expect(view.statusFor(id2), LocalCopyStatus.missing);
    expect(
      counts.fileStatSince(c),
      1,
      reason: 'one verification stat for the absent entry, none for id1',
    );
    expect(counts.probesSince(c), 2);
    expect(view.unknownCount, 0);
  });

  // RED: a failing directory listing during a scan publishes nothing, keeps
  // cached facts, and the next read reports unknown until it can re-list.
  test('a scan I/O error leaves cached facts unchanged', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final exports = _root.exportsDir;
    addTearDown(() {
      _chmodSync(exports, '755');
    });
    final c = _controller();
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    var notifies = 0;
    c.addListener(() => notifies++);
    expect(_chmodSync(exports, '000'), isTrue);
    final scanCounts = _Counters(c);
    await c.reconcileLocalFileFactsForTesting();
    expect(scanCounts.reconcileSince(c), 1);
    expect(notifies, 0, reason: 'an aborted scan changed nothing shown');
    final held = c.localCopyView();
    expect(held.statusFor(id), LocalCopyStatus.unknown);
    expect(held.missingCount, 0);
    expect(held.unknownCount, 1);

    expect(_chmodSync(exports, '755'), isTrue);
    final recoverCounts = _Counters(c);
    final recovered = c.localCopyView();
    expect(recovered.statusFor(id), LocalCopyStatus.exact);
    expect(recoverCounts.dirStatSince(c), 1);
    expect(recoverCounts.listSince(c), 1);
    expect(recoverCounts.fileStatSince(c), 1);
    expect(recoverCounts.probesSince(c), 1);
    expect(recoverCounts.wavSyncSince(c), 0);

    // A fresh controller over an unreadable directory classifies the file as
    // missing from its stat result, and recovers on the next read.
    expect(_chmodSync(exports, '000'), isTrue);
    final fresh = _controller();
    fresh.files = [_entry(id)];
    fresh.exportedPaths = [path];
    fresh.localPathsByFileId[id] = path;
    final blocked = fresh.localCopyView();
    expect(blocked.statusFor(id), LocalCopyStatus.missing);
    expect(blocked.unknownCount, 0);
    expect(_chmodSync(exports, '755'), isTrue);
    final reopened = fresh.localCopyView();
    expect(reopened.statusFor(id), LocalCopyStatus.exact);
  });

  // RED: an expired success time-to-live requests one coalesced background
  // pass, and a pass abandoned by dispose neither counts nor writes.
  test('expired time-to-live requests one coalesced background reconciliation',
      () async {
    var now = DateTime(2026, 1, 1, 12);
    final id = _newFileId();
    _writeOpus(id);
    final c = _controller(clock: () => now);
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    final base = c.localFactsReconcileCountForTesting;

    now = now.add(const Duration(seconds: 6));
    final first = c.localCopyView();
    expect(first.statusFor(id), LocalCopyStatus.exact);
    expect(
      c.localFileFactsPending,
      isTrue,
      reason: 'an expired success time-to-live requests a background pass',
    );
    final second = c.localCopyView();
    expect(second.statusFor(id), LocalCopyStatus.exact);
    await _until(
      () =>
          !c.localFileFactsPending &&
          c.localFactsReconcileCountForTesting > base,
      reason: 'coalesced background reconciliation completes',
    );
    expect(
      c.localFactsReconcileCountForTesting - base,
      1,
      reason: 'two reads in the same window coalesce into one pass',
    );

    now = now.add(const Duration(seconds: 1));
    final early = c.localCopyView();
    expect(early.statusFor(id), LocalCopyStatus.exact);
    expect(c.localFileFactsPending, isFalse);
    expect(c.localFactsReconcileCountForTesting - base, 1);

    now = now.add(const Duration(seconds: 6));
    c.localCopyView();
    expect(c.localFileFactsPending, isTrue);
    await _until(
      () =>
          !c.localFileFactsPending &&
          c.localFactsReconcileCountForTesting > base + 1,
      reason: 'a later expired read requests one more pass',
    );
    expect(c.localFactsReconcileCountForTesting - base, 2);

    // Dispose mid-scan: the abandoned pass must not count, adopt or write.
    final id1 = _newFileId();
    final id2 = _newFileId();
    _writeOpus(id1);
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    Completer<void>? gate;
    Completer<void>? entered;
    final c2 = _controller(
      clock: () => now,
      exportProvenance: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
      localFactsScanHook: () async {
        final current = gate;
        if (current == null) return;
        entered?.complete();
        await current.future;
      },
    );
    await _until(
      () => c2.localLibraryLoaded && index.isLoaded && c2.activeDevice != null,
      reason: 'initial local library load and device settle',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c2.files = [_entry(id1)];
    await c2.refreshLocalFiles();
    await _settleStorage(c2);
    expect(index.recordsForFileId(id1), hasLength(1));
    await ExportProvenanceIndex.debugDrainPendingWrites();
    final provenanceBefore = _root.provenanceFile.readAsBytesSync();
    final nextBefore = index.nextIdentity;
    final countBefore = c2.localFactsReconcileCountForTesting;

    final p2 = _writeOpus(id2);
    c2.exportedPaths = [...c2.exportedPaths, p2];
    c2.localPathsByFileId[id2] = p2;
    c2.files = [_entry(id1), _entry(id2)];

    final myGate = Completer<void>();
    final myEntered = Completer<void>();
    gate = myGate;
    entered = myEntered;
    final pending = c2.reconcileLocalFileFactsForTesting();
    expect(
      await _completes(myEntered, timeout: const Duration(seconds: 2)),
      isTrue,
      reason: 'the reconciliation pass must enter the scan hook',
    );
    c2.dispose();
    myGate.complete();
    await pending;
    await Future<void>.delayed(Duration.zero);

    expect(c2.localFileFactsPending, isFalse);
    expect(
      c2.localFactsReconcileCountForTesting - countBefore,
      0,
      reason: 'a disposed pass never reaches the notify step',
    );
    expect(
      index.recordsForFileId(id2),
      isEmpty,
      reason: 'a disposed pass never adopts the newly seen file',
    );
    expect(index.nextIdentity, nextBefore);
    await ExportProvenanceIndex.debugDrainPendingWrites();
    expect(
      _root.provenanceFile.readAsBytesSync(),
      provenanceBefore,
      reason: 'a disposed pass never writes the provenance index',
    );
  });

  // RED: a cold read over three thousand scanned files performs no per-file
  // synchronous stat, and warm reads stay at one directory stamp check.
  test(
      'a cold read after the asynchronous scan performs no per-file synchronous stat at three thousand files',
      () async {
    const count = 3000;
    final ids = [for (var i = 0; i < count; i++) _newFileId()];
    _root.exportsDir.createSync(recursive: true);
    final bytes = List<int>.filled(160, 0x11);
    for (final id in ids) {
      File(_root.exportPath(id)).writeAsBytesSync(bytes);
    }
    final c = _controller();
    c.files = [for (final id in ids) _entry(id)];

    final scanCounts = _Counters(c);
    final scanWatch = Stopwatch()..start();
    await c.refreshLocalFiles();
    scanWatch.stop();
    expect(
      scanCounts.fileStatSince(c),
      0,
      reason: 'the asynchronous scan must not stat files synchronously',
    );
    await _settleStorage(c);

    final coldCounts = _Counters(c);
    final coldWatch = Stopwatch()..start();
    final view = c.localCopyView();
    var exact = 0;
    for (final file in c.files) {
      if (view.statusFor(file.fileId) == LocalCopyStatus.exact) exact++;
    }
    coldWatch.stop();
    expect(exact, count);
    expect(view.unknownCount, 0);
    expect(view.missingCount, 0);
    expect(coldCounts.fileStatSince(c), 0);
    expect(coldCounts.dirStatSince(c), 1);

    final warmCounts = _Counters(c);
    final warmWatch = Stopwatch()..start();
    final warm = c.unexportedFiles;
    warmWatch.stop();
    expect(warm, isEmpty);
    expect(warmCounts.fileStatSince(c), 0);
    expect(warmCounts.dirStatSince(c), 1);

    final warmMicros = <int>[warmWatch.elapsedMicroseconds];
    for (var i = 0; i < 10; i++) {
      final sw = Stopwatch()..start();
      final again = c.unexportedFiles;
      sw.stop();
      expect(again, isEmpty);
      warmMicros.add(sw.elapsedMicroseconds);
    }
    warmMicros.sort();
    // ignore: avoid_print
    print(
      'timing facts files=$count '
      'scan_ms=${(scanWatch.elapsedMicroseconds / 1000).toStringAsFixed(1)} '
      'cold_view_us=${coldWatch.elapsedMicroseconds} '
      'warm_unexported_median_us=${warmMicros[warmMicros.length ~/ 2]}',
    );
  });

  // RED: synchronous verification is capped at 256 candidates per read
  // entry; the 44-candidate tail is unknown and requests a background pass.
  test('bounded verification caps an unindexed hand-assigned catalogue',
      () async {
    final ids = [for (var i = 0; i < 300; i++) _newFileId()];
    final paths = <String>[];
    for (final id in ids) {
      paths.add(_writeOpus(id));
    }
    final files = [for (final id in ids) _entry(id)];

    RecorderController build() {
      final c = _controller();
      c.files = List.of(files);
      c.exportedPaths = List.of(paths);
      for (var i = 0; i < ids.length; i++) {
        c.localPathsByFileId[ids[i]] = paths[i];
      }
      return c;
    }

    final c = build();
    final counts = _Counters(c);
    final watch = Stopwatch()..start();
    final view = c.localCopyView();
    watch.stop();
    expect(counts.fileStatSince(c), 256,
        reason: 'verification budget is 256 per read entry');
    expect(counts.probesSince(c), 300);
    expect(view.unknownCount, 44);
    expect(view.missingCount, 0);
    expect(
      _countStatus(view, c.files, LocalCopyStatus.exact),
      256,
      reason: 'the first 256 candidates are decided exact',
    );
    expect(
      _countStatus(view, c.files, LocalCopyStatus.unknown),
      44,
      reason: 'the tail past the budget is unknown',
    );
    expect(
      c.localFileFactsPending,
      isTrue,
      reason: 'an unknown read requests a background reconciliation',
    );
    c.dispose();

    final second = build();
    final unexported = second.unexportedFiles;
    expect(unexported, hasLength(44));
    expect(
      second.localFileFactsPending,
      isTrue,
      reason: 'a legacy getter seeing unknown also requests a pass',
    );
    second.dispose();
    // ignore: avoid_print
    print(
      'timing bounded-verification n=300 first_read_us=${watch.elapsedMicroseconds}',
    );
  });

  // RED: the local catalogue load publishes facts together with the
  // catalogue, without a synchronous stat per scanned or adopted path.
  test('local catalogue load publishes facts together with the catalogue',
      () async {
    final ids = [for (var i = 0; i < 250; i++) _newFileId()];
    for (final id in ids) {
      _writeOpus(id);
    }
    final c = _controller(
      load: true,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    );
    await _until(() => c.localLibraryLoaded, reason: 'local library loaded');
    expect(
      c.localFileStatCountForTesting,
      0,
      reason: 'the load scan must publish facts without a synchronous stat',
    );
    await _settleStorage(c);
    c.autoRealtime = false;
    c.files = [for (final id in ids) _entry(id)];

    final counts = _Counters(c);
    final view = c.localCopyView();
    expect(view.unknownCount, 0);
    expect(view.missingCount, 0);
    expect(_countStatus(view, c.files, LocalCopyStatus.exact), 250);
    expect(counts.fileStatSince(c), 0);
    expect(counts.dirStatSince(c), 1);
  });

  // RED: an internal write path (delete) updates facts precisely, so the
  // next read entry costs one directory stamp check and no listing.
  test('internal write paths update facts precisely before the next read',
      () async {
    final id1 = _newFileId();
    final id2 = _newFileId();
    final p1 = _writeOpus(id1);
    _writeOpus(id2);
    final c = _controller();
    c.files = [_entry(id1), _entry(id2)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    final preciseBefore = _Counters(c);

    final removed = await c.deleteLocalExports([p1]);
    expect(removed.deleted, 1);
    expect(removed.failed, isEmpty);
    expect(
      preciseBefore.preciseSince(c),
      inInclusiveRange(1, 4),
      reason: 'a single delete is an O(1) precise update',
    );
    await _settleStorage(c);

    final counts = _Counters(c);
    final view = c.localCopyView();
    expect(view.statusFor(id1), LocalCopyStatus.missing);
    expect(view.statusFor(id2), LocalCopyStatus.exact);
    expect(counts.fileStatSince(c), 0);
    expect(counts.dirStatSince(c), 1);
    expect(counts.listSince(c), 0);
    expect(counts.probesSince(c), 1);
  });

  // LOCK: a manual refresh re-reads facts from disk and reports the
  // truncated file as missing.
  test('manual refresh re-reads facts from disk', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.missing);
    final missing = c.unexportedFiles;
    expect(missing.map((f) => f.fileId).toList(), [id]);
  });

  // RED: a completed device inventory write triggers a reconciliation pass
  // that notices a truncated file without any manual refresh.
  test('an inventory write triggers reconciliation for a truncated file',
      () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final ble = _FakeBle();
    final c = _controller(ble: ble);
    c.files = [_entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);
    expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

    _truncateInPlace(path, 80, modified: DateTime(2020, 1, 2, 12));
    ble.emitSingleListPage({id: 20});
    await _until(
      () => c.files.any((f) => f.fileId == id),
      timeout: const Duration(seconds: 1),
      reason: 'the single inventory page is applied',
    );
    final reconciled = await _waitFor(
      () => c.unexportedFiles.any((f) => f.fileId == id),
      timeout: const Duration(seconds: 2),
    );
    expect(
      reconciled,
      isTrue,
      reason: 'the inventory write must trigger a reconciliation pass',
    );
    expect(c.unexportedFiles.map((f) => f.fileId).toList(), [id]);
  });

  // RED: a kept WAV whose header is older than two seconds keeps its verdict
  // from memory with no stat or open. The background pass re-reads headers
  // asynchronously once the reconciliation time-to-live expires: it stays
  // silent when nothing shown changed and notifies once when a re-read header
  // no longer matches.
  test('expired WAV headers are resolved asynchronously without synchronous opens',
      () async {
    var now = DateTime(2026, 1, 1, 12);
    final ids = [for (var i = 0; i < 300; i++) _newFileId()];
    final wavBytes = _wavForOpusFrames(1);
    _root.exportsDir.createSync(recursive: true);
    for (final id in ids) {
      File(p.join(_root.exportsDir.path, '$id.wav'))
          .writeAsBytesSync(wavBytes);
    }
    final c = _controller(clock: () => now);
    c.files = [for (final id in ids) _entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);

    now = now.add(const Duration(seconds: 1));
    final freshCounts = _Counters(c);
    final fresh = c.localCopyView();
    expect(_countStatus(fresh, c.files, LocalCopyStatus.exact), 300);
    expect(freshCounts.fileStatSince(c), 0);
    expect(freshCounts.wavSyncSince(c), 0);
    expect(c.localFileFactsPending, isFalse);

    now = now.add(const Duration(seconds: 2));
    final staleCounts = _Counters(c);
    final stale = c.localCopyView();
    expect(
      _countStatus(stale, c.files, LocalCopyStatus.exact),
      300,
      reason: 'an expired WAV header keeps its verdict without opening the file',
    );
    expect(stale.unknownCount, 0);
    expect(staleCounts.fileStatSince(c), 0);
    expect(staleCounts.wavSyncSince(c), 0);
    expect(
      c.localFileFactsPending,
      isFalse,
      reason: 'nothing is requested before the reconciliation time-to-live',
    );

    now = now.add(const Duration(seconds: 3));
    final dueCounts = _Counters(c);
    final due = c.localCopyView();
    expect(_countStatus(due, c.files, LocalCopyStatus.exact), 300);
    expect(dueCounts.fileStatSince(c), 0);
    expect(dueCounts.wavSyncSince(c), 0);
    expect(
      c.localFileFactsPending,
      isTrue,
      reason: 'the expired time-to-live requests one background pass',
    );

    var notifies = 0;
    c.addListener(() => notifies++);
    await c.reconcileLocalFileFactsForTesting();
    expect(
      notifies,
      0,
      reason: 'a header refresh that changes nothing shown stays silent',
    );
    final resolvedCounts = _Counters(c);
    final resolved = c.localCopyView();
    expect(_countStatus(resolved, c.files, LocalCopyStatus.exact), 300);
    expect(resolvedCounts.fileStatSince(c), 0);
    expect(
      c.localWavHeaderSyncReadCountForTesting - dueCounts.wavSync,
      0,
      reason: 'the background header read must not use the synchronous reader',
    );
    expect(c.localFileFactsPending, isFalse);

    // The cached header is only as good as the last background pass: a header
    // rewritten in place to another valid duration, at the same length and
    // the same mtime, keeps the old verdict until the next pass re-reads it.
    final flippedId = ids.first;
    final flippedPath = p.join(_root.exportsDir.path, '$flippedId.wav');
    final flippedBefore = File(flippedPath).statSync();
    final rewrittenHeader = Uint8List.fromList(wavBytes);
    final rewrittenView = ByteData.sublistView(rewrittenHeader);
    rewrittenView.setUint32(
      28,
      rewrittenView.getUint32(28, Endian.little) * 2,
      Endian.little,
    );
    File(flippedPath)
      ..writeAsBytesSync(rewrittenHeader, flush: true)
      ..setLastModifiedSync(flippedBefore.modified);
    now = now.add(const Duration(seconds: 6));
    expect(c.localCopyView().statusFor(flippedId), LocalCopyStatus.exact);
    expect(c.localFileFactsPending, isTrue);
    await c.reconcileLocalFileFactsForTesting();
    expect(
      notifies,
      1,
      reason: 'a re-read header that no longer matches notifies exactly once',
    );
    expect(
      c.localWavHeaderSyncReadCountForTesting - resolvedCounts.wavSync,
      0,
      reason: 'that header refresh also used the asynchronous reader',
    );
    final flippedCounts = _Counters(c);
    final flipped = c.localCopyView();
    expect(flipped.statusFor(flippedId), LocalCopyStatus.missing);
    expect(_countStatus(flipped, c.files, LocalCopyStatus.exact), 299);
    expect(
      flippedCounts.fileStatSince(c),
      1,
      reason: 'only the inexact row is verified on read',
    );
    expect(flippedCounts.wavSyncSince(c), 1);
    expect(c.localFileFactsPending, isFalse);

    // A reusable-but-inexact WAV with an expired header is still verified
    // within the budget: the synchronous header read reports missing, and a
    // valid header rewritten at the same length becomes exact.
    final badId = _newFileId();
    final badPath = p.join(_root.exportsDir.path, '$badId.wav');
    File(badPath).writeAsBytesSync(Uint8List(wavBytes.length));
    final c2 = _controller(clock: () => now);
    c2.files = [_entry(badId)];
    c2.exportedPaths = [badPath];
    c2.localPathsByFileId[badId] = badPath;
    await c2.refreshLocalFiles();
    await _settleStorage(c2);
    now = now.add(const Duration(seconds: 3));

    final badCounts = _Counters(c2);
    final bad = c2.localCopyView();
    expect(bad.statusFor(badId), LocalCopyStatus.missing);
    expect(
      badCounts.fileStatSince(c2),
      1,
      reason: 'the inexact WAV is verified within the budget',
    );
    expect(badCounts.wavSyncSince(c2), 1);
    File(badPath).writeAsBytesSync(wavBytes, flush: true);
    File(badPath).setLastModifiedSync(now);
    final rewritten = c2.localCopyView();
    expect(rewritten.statusFor(badId), LocalCopyStatus.exact);
    expect(
      c2.localWavHeaderSyncReadCountForTesting - badCounts.wavSync,
      2,
      reason: 'both reads verified the header synchronously',
    );
    c2.dispose();
  });

  // RED: candidates whose cached facts already fail exactness stay missing
  // past the verification budget, and a refresh of unchanged facts is silent.
  test('exactness-false candidates past the budget stay missing, not unknown',
      () async {
    var now = DateTime(2026, 1, 1, 12);
    final ids = [for (var i = 0; i < 300; i++) _newFileId()];
    for (final id in ids) {
      _writeOpus(id, bytes: 80);
    }
    final c = _controller(clock: () => now);
    c.files = [for (final id in ids) _entry(id)];
    await c.refreshLocalFiles();
    await _settleStorage(c);

    final firstCounts = _Counters(c);
    final first = c.localCopyView();
    expect(first.missingCount, 300);
    expect(first.unknownCount, 0);
    expect(firstCounts.fileStatSince(c), 256);
    expect(firstCounts.probesSince(c), 300);
    expect(firstCounts.wavSyncSince(c), 0);
    expect(firstCounts.reconcileSince(c), 0);
    expect(
      c.localFileFactsPending,
      isFalse,
      reason: 'within the TTL the refused tail is decided from cached facts',
    );

    now = now.add(const Duration(seconds: 6));
    final base = c.localFactsReconcileCountForTesting;
    final expired = c.localCopyView();
    expect(expired.missingCount, 300);
    expect(expired.unknownCount, 0);
    expect(
      c.localFileFactsPending,
      isTrue,
      reason: 'an expired time-to-live requests a background pass',
    );

    var notifies = 0;
    c.addListener(() => notifies++);
    await c.reconcileLocalFileFactsForTesting();
    expect(c.localFactsReconcileCountForTesting - base, 1);
    expect(
      notifies,
      0,
      reason: 'a refresh of unchanged facts notifies nobody',
    );
    final after = c.localCopyView();
    expect(after.missingCount, 300);
    expect(after.unknownCount, 0);
  });

  // RED: verification stops at the first exact candidate, an unmapped row
  // costs nothing, and a candidate over the budget makes the row unknown
  // instead of missing.
  test('verification ends at the first exact candidate and unknown wins over missing',
      () async {
    _root.exportsDir.createSync(recursive: true);

    // (a) a missing catalogue `.wav` before an exact canonical `.opus`.
    final idA = _newFileId();
    _writeOpus(idA, bytes: 160, fill: 0x33);
    final wavA = p.join(_root.exportsDir.path, '$idA.wav');
    final cA = _controller();
    cA.files = [_entry(idA)];
    cA.exportedPaths = [wavA];
    cA.localPathsByFileId[idA] = wavA;
    final aCounts = _Counters(cA);
    final viewA = cA.localCopyView();
    expect(viewA.statusFor(idA), LocalCopyStatus.exact);
    expect(viewA.missingCount, 0);
    expect(aCounts.probesSince(cA), 2);
    cA.dispose();

    // (b) 255 nonexistent mapped entries consume the budget; the next row's
    // missing `.wav` is the 256th check and its missing canonical `.opus`
    // candidate is refused, so that row is unknown.
    final mappedIds = [for (var i = 0; i < 255; i++) _newFileId()];
    final mappedEntries = <OfflineFileEntry>[];
    final mappedPaths = <String>[];
    for (final id in mappedIds) {
      mappedEntries.add(_entry(id));
      mappedPaths.add(_root.exportPath(id));
    }
    final idB = _newFileId();
    final bWav = p.join(_root.exportsDir.path, '$idB.wav');
    final bEntry = _entry(idB);
    final unmappedId = _newFileId();
    final unmapped = _entry(unmappedId);
    final cB = _controller();
    cB.files = [...mappedEntries, bEntry, unmapped];
    cB.exportedPaths = [...mappedPaths, bWav];
    for (var i = 0; i < mappedIds.length; i++) {
      cB.localPathsByFileId[mappedIds[i]] = mappedPaths[i];
    }
    cB.localPathsByFileId[idB] = bWav;
    final bCounts = _Counters(cB);
    final viewB = cB.localCopyView();
    expect(
      viewB.statusFor(idB),
      LocalCopyStatus.unknown,
      reason: 'a missing candidate refused by the budget leaves the row unknown',
    );
    expect(viewB.unknownCount, 1);
    expect(viewB.missingCount, 256);
    expect(bCounts.fileStatSince(cB), 256);
    expect(bCounts.probesSince(cB), 257);
    for (final id in mappedIds) {
      expect(viewB.statusFor(id), LocalCopyStatus.missing);
    }
    expect(viewB.statusFor(unmappedId), LocalCopyStatus.missing);

    // (c) an unmapped row has no candidates and costs no probe or stat.
    final cCounts = _Counters(cB);
    expect(cB.localCopyStatusFor(unmapped), LocalCopyStatus.missing);
    expect(cCounts.probesSince(cB), 0);
    expect(cCounts.fileStatSince(cB), 0);
    cB.dispose();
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

  /// Emits an unsolicited single-page 1A/0E inventory: [entries] maps file id
  /// to the raw list size units the device reports (20 per 20 ms frame).
  void emitSingleListPage(Map<int, int> entries) {
    if (_packets.isClosed) return;
    final data = ByteData(2 + entries.length * 8 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      data.setUint32(offset + 4, entry.value, Endian.little);
      offset += 8;
    }
    data.setUint32(offset, 0, Endian.little);
    data.setUint32(offset + 4, 0, Endian.little);
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    if (!_packets.isClosed) await _packets.close();
    if (!_connection.isClosed) await _connection.close();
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
