// Performance and scaling checks for the local-copy facts index: the
// device-tab read path, asynchronous reconciliation, the Wi-Fi target
// re-verification pass, internal registration and external directory
// changes.
//
// Every fixture is synthetic and lives under a private temporary directory;
// no device, socket or fixed port is involved. Timings are printed for
// diagnostics only and are never asserted.

// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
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

  File get settingsFile =>
      File(p.join(root.path, AppPaths.appDirName, 'app_settings.json'));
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

int _newFileId() {
  final seconds = DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int fileId) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: 20);

String _writeOpus(int fileId, {int bytes = 160, int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

Uint8List _oneFrameWav() {
  const headerBytes = 44;
  const pcmBytes = 1920;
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

String _digest(int seed) =>
    (seed & 0xffffffff).toRadixString(16).padLeft(8, '0') * 4;

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 40));

Future<void> _prime(RecorderController c) async {
  await c.refreshLocalFiles();
  await c.refreshLocalStorageUsage();
  await _settle();
}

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
  int wavSyncSince(RecorderController c) =>
      c.localWavHeaderSyncReadCountForTesting - wavSync;
  int preciseSince(RecorderController c) =>
      c.localFactsPreciseUpdateCountForTesting - precise;
  int reconcileSince(RecorderController c) =>
      c.localFactsReconcileCountForTesting - reconcile;
}

/// Periodically samples the event loop and records the longest gap between
/// two resumptions, including the trailing gap after the work returned.
class _LagProbe {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _ticks = 0;
  int _lastUs = 0;
  int _maxGapUs = 0;
  int _over8Ms = 0;

  void start() {
    _lastUs = _clock.elapsedMicroseconds;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = _clock.elapsedMicroseconds;
      _record(now - _lastUs);
      _lastUs = now;
      _ticks++;
    });
  }

  void _record(int gapUs) {
    if (gapUs > _maxGapUs) _maxGapUs = gapUs;
    if (gapUs > 8000) _over8Ms++;
  }

  void finish() {
    _timer?.cancel();
    _timer = null;
    _record(_clock.elapsedMicroseconds - _lastUs);
  }

  double get maxGapMs => _maxGapUs / 1000.0;
  int get ticks => _ticks;
  int get over8Ms => _over8Ms;
}

RecorderController _controller({
  _FakeBle? ble,
  _FakePull? pull,
  ExportProvenanceIndex? index,
}) {
  final fakeBle = ble ?? _FakeBle();
  final c = RecorderController(
    loadPersistedState: false,
    ble: fakeBle,
    blePull: pull,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
    localStorageRefreshMinInterval: const Duration(hours: 1),
  );
  c
    ..autoRealtime = false
    ..bound = false
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  addTearDown(() async {
    c.dispose();
    await fakeBle.dispose();
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });
  return c;
}

// ── file-open counting through IOOverrides ────────────────────────────────

class _OpenCounters {
  int opened = 0;
  int statSync = 0;
}

final class _CountingOverrides extends IOOverrides {
  _CountingOverrides(this.counters);

  final _OpenCounters counters;
  static final _NoopOverrides _noop = _NoopOverrides();

  @override
  File createFile(String path) =>
      _CountingFile(IOOverrides.runWithIOOverrides(() => File(path), _noop), counters);
}

final class _NoopOverrides extends IOOverrides {}

final class _CountingFile implements File {
  _CountingFile(this._inner, this._counters);

  final File _inner;
  final _OpenCounters _counters;

  @override
  String get path => _inner.path;

  @override
  Uri get uri => _inner.uri;

  @override
  Directory get parent => _inner.parent;

  @override
  File get absolute => _inner.absolute;

  @override
  bool get isAbsolute => _inner.isAbsolute;

  @override
  FileStat statSync() {
    _counters.statSync++;
    return _inner.statSync();
  }

  @override
  Future<FileStat> stat() {
    _counters.statSync++;
    return _inner.stat();
  }

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) {
    _counters.opened++;
    return _inner.open(mode: mode);
  }

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) {
    _counters.opened++;
    return _inner.openSync(mode: mode);
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    _counters.opened++;
    return _inner.openRead(start, end);
  }

  @override
  Future<Uint8List> readAsBytes() {
    _counters.opened++;
    return _inner.readAsBytes();
  }

  @override
  Uint8List readAsBytesSync() {
    _counters.opened++;
    return _inner.readAsBytesSync();
  }

  @override
  String toString() => _inner.toString();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw StateError('unexpected File member ${invocation.memberName}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_copy_perf_');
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
    try {
      if (_root.settingsFile.existsSync()) _root.settingsFile.deleteSync();
    } catch (_) {}
  });

  tearDown(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });

  test(
    'steady-state device-tab view at thousands of files opens no file and '
    'stats only the directory',
    () async {
      // Plain .opus library, no active device: ownership is decided in memory.
      const n = 3000;
      final ids = [for (var i = 0; i < n; i++) _newFileId()];
      final entries = [for (final id in ids) _entry(id)];
      for (final id in ids) {
        _writeOpus(id);
      }
      final c = _controller();
      try {
        c.files = entries;
        await _prime(c);
        final before = _Counters(c);
        final oc = _OpenCounters();
        final watch = Stopwatch()..start();
        final view = IOOverrides.runWithIOOverrides(
          () => c.localCopyView(),
          _CountingOverrides(oc),
        );
        watch.stop();
        expect(view.missingCount, 0);
        expect(view.unknownCount, 0);
        expect(view.statusFor(ids.first), LocalCopyStatus.exact);
        expect(view.statusFor(ids.last), LocalCopyStatus.exact);
        expect(before.fileStatSince(c), 0);
        expect(before.dirStatSince(c), 1);
        expect(before.listSince(c), 0);
        expect(before.wavSyncSince(c), 0);
        expect(oc.opened, 0);
        expect(oc.statSync, 0);
        print(
          'timing steady_read n=$n us=${watch.elapsedMicroseconds} '
          'file_stats=${before.fileStatSince(c)} '
          'dir_stats=${before.dirStatSince(c)} '
          'listings=${before.listSince(c)} opens=${oc.opened}',
        );
        final warm = <int>[];
        for (var i = 0; i < 11; i++) {
          final w = Stopwatch()..start();
          final v = c.localCopyView();
          w.stop();
          expect(v.missingCount, 0);
          warm.add(w.elapsedMicroseconds);
        }
        warm.sort();
        expect(c.localFileStatCountForTesting - before.fileStat, 0);
        print(
          'timing steady_read_warm n=$n median_us=${warm[warm.length ~/ 2]} '
          'min_us=${warm.first} max_us=${warm.last} '
          'file_stats=${c.localFileStatCountForTesting - before.fileStat} '
          'dir_stats=${c.localDirStatCountForTesting - before.dirStat}',
        );
      } finally {
        c.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'steady-state view with recorded copies and provenance enabled opens no '
    'file for ownership or wav headers',
    () async {
      const n = 800;
      const device = 'recorder-perf-a';
      final ids = [for (var i = 0; i < n; i++) _newFileId()];
      final entries = [for (final id in ids) _entry(id)];
      final index = ExportProvenanceIndex(enabled: false);
      final paths = <String>[];
      for (final id in ids) {
        final path = _writeOpus(id);
        final modifiedUs = File(path).statSync().modified.microsecondsSinceEpoch;
        index.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: id,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: device,
          bytes: 160,
          modifiedUs: modifiedUs,
          changedUs: modifiedUs,
          sampleDigest: _digest(id),
        );
        paths.add(path);
      }
      final c = _controller(index: index);
      try {
        c
          ..activeDevice = _device(device)
          ..files = entries;
        await _prime(c);
        final before = _Counters(c);
        final oc = _OpenCounters();
        final watch = Stopwatch()..start();
        final view = IOOverrides.runWithIOOverrides(
          () => c.localCopyView(),
          _CountingOverrides(oc),
        );
        watch.stop();
        expect(view.missingCount, 0);
        expect(view.unknownCount, 0);
        expect(view.statusFor(ids.first), LocalCopyStatus.exact);
        expect(before.fileStatSince(c), 0);
        expect(before.dirStatSince(c), 1);
        expect(before.wavSyncSince(c), 0);
        expect(oc.opened, 0);
        expect(oc.statSync, 0);
        print(
          'timing steady_read_recorded_opus n=$n us='
          '${watch.elapsedMicroseconds} '
          'file_stats=${before.fileStatSince(c)} '
          'dir_stats=${before.dirStatSince(c)} '
          'wav_sync=${before.wavSyncSince(c)} opens=${oc.opened}',
        );
      } finally {
        c.dispose();
      }

      // Kept .wav copies with matching records: no synchronous header open.
      await _resetExportsDir();
      const wavN = 500;
      final wavIds = [for (var i = 0; i < wavN; i++) _newFileId()];
      final wavEntries = [for (final id in wavIds) _entry(id)];
      final wavIndex = ExportProvenanceIndex(enabled: false);
      final wavBytes = _oneFrameWav();
      for (final id in wavIds) {
        final path = p.join(_root.exportsDir.path, '$id.wav');
        File(path).writeAsBytesSync(wavBytes);
        final modifiedUs = File(path).statSync().modified.microsecondsSinceEpoch;
        wavIndex.recordDerivative(
          path: path,
          origin: ExportOrigin.wifi,
          identity: id,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: device,
          bytes: wavBytes.length,
          modifiedUs: modifiedUs,
          changedUs: modifiedUs,
          sampleDigest: _digest(id + 7),
        );
      }
      final cw = _controller(index: wavIndex);
      try {
        cw
          ..activeDevice = _device(device)
          ..files = wavEntries;
        await _prime(cw);
        final before = _Counters(cw);
        final oc = _OpenCounters();
        final watch = Stopwatch()..start();
        final view = IOOverrides.runWithIOOverrides(
          () => cw.localCopyView(),
          _CountingOverrides(oc),
        );
        watch.stop();
        expect(view.missingCount, 0);
        expect(view.unknownCount, 0);
        expect(view.statusFor(wavIds.first), LocalCopyStatus.exact);
        expect(before.fileStatSince(cw), 0);
        expect(before.dirStatSince(cw), 1);
        expect(before.wavSyncSince(cw), 0);
        expect(oc.opened, 0);
        expect(oc.statSync, 0);
        print(
          'timing steady_read_recorded_wav n=$wavN us='
          '${watch.elapsedMicroseconds} '
          'file_stats=${before.fileStatSince(cw)} '
          'dir_stats=${before.dirStatSince(cw)} '
          'wav_sync=${before.wavSyncSince(cw)} opens=${oc.opened}',
        );
      } finally {
        cw.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'reconciliation at three thousand files: wall time and longest '
    'synchronous stall',
    () async {
      const n = 3000;
      final ids = [for (var i = 0; i < n; i++) _newFileId()];
      final entries = [for (final id in ids) _entry(id)];
      for (final id in ids) {
        _writeOpus(id);
      }

      // (a) Plain reconcile over an unchanged, already indexed directory.
      final c = _controller();
      try {
        c.files = entries;
        await _prime(c);
        final before = _Counters(c);
        var notifies = 0;
        c.addListener(() => notifies++);
        final probe = _LagProbe()..start();
        final watch = Stopwatch()..start();
        await c.reconcileLocalFileFactsForTesting();
        watch.stop();
        probe.finish();
        expect(before.reconcileSince(c), 1);
        expect(before.fileStatSince(c), 0);
        expect(before.listSince(c), 1);
        expect(notifies, 0);
        print(
          'timing reconcile_unchanged n=$n wall_ms='
          '${(watch.elapsedMicroseconds / 1000).toStringAsFixed(2)} '
          'max_gap_ms=${probe.maxGapMs.toStringAsFixed(2)} '
          'ticks=${probe.ticks} gaps_over_8ms=${probe.over8Ms} '
          'file_stats=${before.fileStatSince(c)} '
          'listings=${before.listSince(c)} '
          'notifies=$notifies',
        );
        // Repeat two more passes to see how stable the stall is.
        for (var round = 2; round <= 3; round++) {
          final beforeRound = _Counters(c);
          final roundProbe = _LagProbe()..start();
          final roundWatch = Stopwatch()..start();
          await c.reconcileLocalFileFactsForTesting();
          roundWatch.stop();
          roundProbe.finish();
          expect(beforeRound.reconcileSince(c), 1);
          expect(beforeRound.fileStatSince(c), 0);
          expect(notifies, 0);
          print(
            'timing reconcile_unchanged_round$round n=$n wall_ms='
            '${(roundWatch.elapsedMicroseconds / 1000).toStringAsFixed(2)} '
            'max_gap_ms=${roundProbe.maxGapMs.toStringAsFixed(2)} '
            'ticks=${roundProbe.ticks} '
            'gaps_over_8ms=${roundProbe.over8Ms} notifies=$notifies',
          );
        }
      } finally {
        c.dispose();
      }

      // (b) Reconcile that adopts 3000 unrecorded files for one device:
      // fingerprint capture runs synchronously in 32-path slices.
      final index = ExportProvenanceIndex(enabled: false);
      final ca = _controller(index: index);
      try {
        final paths = [for (final id in ids) p.join(_root.exportsDir.path, '$id.opus')];
        ca
          ..activeDevice = _device('recorder-perf-a')
          ..files = entries
          ..exportedPaths = paths;
        for (var i = 0; i < n; i++) {
          ca.localPathsByFileId[ids[i]] = paths[i];
        }
        await _settle();
        var notifies = 0;
        ca.addListener(() => notifies++);
        final probe = _LagProbe()..start();
        final watch = Stopwatch()..start();
        await ca.reconcileLocalFileFactsForTesting();
        watch.stop();
        probe.finish();
        var recorded = 0;
        for (final path in paths) {
          if (index.recordFor(path) != null) recorded++;
        }
        expect(recorded, n);
        expect(index.knownDeviceIds, {'recorder-perf-a'});
        expect(notifies, 1);
        print(
          'timing reconcile_adopt n=$n wall_ms='
          '${(watch.elapsedMicroseconds / 1000).toStringAsFixed(2)} '
          'max_gap_ms=${probe.maxGapMs.toStringAsFixed(2)} '
          'ticks=${probe.ticks} gaps_over_8ms=${probe.over8Ms} '
          'recorded=$recorded notifies=$notifies',
        );
      } finally {
        ca.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'wifi entry re-verification cost at thousands of candidates, with and '
    'without a cached directory snapshot',
    () async {
      const sizes = <int>[500, 1500, 3000];
      final ids = [for (var i = 0; i < 3000; i++) _newFileId()];
      final c = _controller();
      try {
        var written = 0;
        for (final size in sizes) {
          for (var i = written; i < size; i++) {
            _writeOpus(ids[i]);
          }
          written = size;
          c.files = [for (var i = 0; i < size; i++) _entry(ids[i])];
          await _prime(c);
          final before = _Counters(c);
          final probe = _LagProbe()..start();
          final watch = Stopwatch()..start();
          final endpoint = await c.beginWifiExport();
          watch.stop();
          probe.finish();
          expect(endpoint, isNull);
          expect(before.fileStatSince(c), size);
          expect(before.listSince(c), 0);
          expect(before.wavSyncSince(c), 0);
          expect(before.preciseSince(c), size + (size + 7) ~/ 8);
          final us = watch.elapsedMicroseconds;
          print(
            'timing wifi_reverify n=$size wall_ms='
            '${(us / 1000).toStringAsFixed(2)} '
            'per_candidate_us=${(us / size).toStringAsFixed(1)} '
            'max_gap_ms=${probe.maxGapMs.toStringAsFixed(2)} '
            'file_stats=${before.fileStatSince(c)} '
            'precise=${before.preciseSince(c)} '
            'listings=${before.listSince(c)}',
          );
        }

        // Isolate the cost of the per-candidate precise adopt with the same
        // fresh candidate stats but no directory snapshot to copy.
        c.invalidateLocalFileFactsForTesting();
        await _settle();
        final before = _Counters(c);
        final probe = _LagProbe()..start();
        final watch = Stopwatch()..start();
        final endpoint = await c.beginWifiExport();
        watch.stop();
        probe.finish();
        expect(endpoint, isNull);
        expect(before.fileStatSince(c), 3000);
        expect(before.preciseSince(c), 3000 + (3000 + 7) ~/ 8);
        print(
          'timing wifi_reverify_no_snapshot n=3000 wall_ms='
          '${(watch.elapsedMicroseconds / 1000).toStringAsFixed(2)} '
          'per_candidate_us='
          '${(watch.elapsedMicroseconds / 3000).toStringAsFixed(1)} '
          'max_gap_ms=${probe.maxGapMs.toStringAsFixed(2)} '
          'file_stats=${before.fileStatSince(c)} '
          'precise=${before.preciseSince(c)}',
        );
      } finally {
        c.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'wifi entry re-verification over kept wav copies re-reads every header '
    'synchronously',
    () async {
      const n = 800;
      final ids = [for (var i = 0; i < n; i++) _newFileId()];
      final entries = [for (final id in ids) _entry(id)];
      final wavBytes = _oneFrameWav();
      _root.exportsDir.createSync(recursive: true);
      for (final id in ids) {
        File(
          p.join(_root.exportsDir.path, '$id.wav'),
        ).writeAsBytesSync(wavBytes);
      }
      final c = _controller();
      try {
        c.files = entries;
        await _prime(c);
        expect(c.localCopyView().missingCount, 0);
        final before = _Counters(c);
        final probe = _LagProbe()..start();
        final watch = Stopwatch()..start();
        final endpoint = await c.beginWifiExport();
        watch.stop();
        probe.finish();
        expect(endpoint, isNull);
        expect(before.fileStatSince(c), n);
        expect(before.wavSyncSince(c), n);
        expect(before.listSince(c), 0);
        final us = watch.elapsedMicroseconds;
        print(
          'timing wifi_reverify_wav n=$n wall_ms='
          '${(us / 1000).toStringAsFixed(2)} '
          'per_candidate_us=${(us / n).toStringAsFixed(1)} '
          'max_gap_ms=${probe.maxGapMs.toStringAsFixed(2)} '
          'file_stats=${before.fileStatSince(c)} '
          'wav_sync=${before.wavSyncSince(c)} '
          'precise=${before.preciseSince(c)}',
        );
      } finally {
        c.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'one internal registration and one external directory change keep the '
    'next read bounded',
    () async {
      const n = 3000;
      final ids = [for (var i = 0; i < n; i++) _newFileId()];
      final entries = [for (final id in ids) _entry(id)];
      for (final id in ids) {
        _writeOpus(id);
      }
      final newId = _newFileId();
      final newPath = p.join(_root.exportsDir.path, '$newId.opus');
      final pull = _FakePull(
        onPull: (file) async {
          File(newPath).writeAsBytesSync(List<int>.filled(160, 0x33));
          return newPath;
        },
      );
      final c = _controller(pull: pull);
      try {
        c.files = entries;
        await _prime(c);

        // Internal registration through the live BLE single-download path.
        final newEntry = _entry(newId);
        c.files = [...entries, newEntry];
        await c.downloadFileOverBle(newEntry);
        expect(c.localPathsByFileId[newId], newPath);
        await _settle();
        final before = _Counters(c);
        final watch = Stopwatch()..start();
        final view = c.localCopyView();
        watch.stop();
        expect(view.missingCount, 0);
        expect(view.unknownCount, 0);
        expect(view.statusFor(newId), LocalCopyStatus.exact);
        expect(before.fileStatSince(c), 0);
        expect(before.dirStatSince(c), 1);
        expect(before.listSince(c), 0);
        print(
          'timing after_registration n=${n + 1} us='
          '${watch.elapsedMicroseconds} '
          'file_stats=${before.fileStatSince(c)} '
          'dir_stats=${before.dirStatSince(c)} '
          'listings=${before.listSince(c)}',
        );

        // External directory change: one file created outside the app.
        final externalId = _newFileId();
        final externalPath = p.join(_root.exportsDir.path, '$externalId.opus');
        File(externalPath).writeAsBytesSync(List<int>.filled(160, 0x44));
        c.exportedPaths = [...c.exportedPaths, externalPath];
        c.localPathsByFileId[externalId] = externalPath;
        c.files = [...entries, newEntry, _entry(externalId)];
        final beforeExt = _Counters(c);
        final watchExt = Stopwatch()..start();
        final viewExt = c.localCopyView();
        watchExt.stop();
        expect(viewExt.missingCount, 0);
        expect(viewExt.statusFor(externalId), LocalCopyStatus.exact);
        expect(beforeExt.listSince(c), 1);
        expect(beforeExt.dirStatSince(c), 1);
        print(
          'timing after_external_change n=${n + 2} us='
          '${watchExt.elapsedMicroseconds} '
          'file_stats=${beforeExt.fileStatSince(c)} '
          'dir_stats=${beforeExt.dirStatSince(c)} '
          'listings=${beforeExt.listSince(c)}',
        );
      } finally {
        c.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

Future<void> _resetExportsDir() async {
  try {
    if (_root.exportsDir.existsSync()) {
      _root.exportsDir.deleteSync(recursive: true);
    }
  } catch (_) {}
  _root.exportsDir.createSync(recursive: true);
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

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    if (!_packets.isClosed) await _packets.close();
    if (!_connection.isClosed) await _connection.close();
  }
}

class _FakePull extends BleFilePull {
  _FakePull({required this.onPull})
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final Future<String> Function(OfflineFileEntry file) onPull;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    final path = await onPull(file);
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return path;
  }

  @override
  void cancel() {}
}
