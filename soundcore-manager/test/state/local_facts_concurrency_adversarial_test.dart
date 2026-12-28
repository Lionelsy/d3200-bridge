// Adversarial concurrency regressions for the local-file facts index and the
// catalogue refresh: a write that races a directory scan must never make the
// catalogue drop recordings that were already listed.
//
// Every fixture is a private temporary root with in-memory transports; no
// device, socket or fixed port is involved.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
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
}

late _TestRoot _root;

Future<_TestRoot> _installTestRoot(String prefix) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  AppPaths.debugRootOverride = root;
  return _TestRoot(root);
}

Future<void> _drain(Future<void> pending) async {
  try {
    await pending.timeout(const Duration(seconds: 2));
  } catch (_) {}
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

OfflineFileEntry _entry(int fileId) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: 20);

String get _provenancePath =>
    p.join(_root.root.path, 'provenance_adv.json');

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

RecorderController _controller({
  Future<void> Function()? localFactsScanHook,
  WifiExportService? wifi,
  ExportProvenanceIndex? exportProvenance,
}) {
  final fakeBle = _FakeBle();
  final c = RecorderController(
    loadPersistedState: false,
    ble: fakeBle,
    wifi: wifi,
    exportProvenance: exportProvenance,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
    localFactsScanHook: localFactsScanHook,
  );
  c.autoRealtime = false;
  c.bound = false;
  c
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

final class _NoopIoOverrides extends IOOverrides {}

/// Wraps `Directory(target)` so the first `list()` touches the directory after
/// its entries have been yielded but before the scan's second directory stat.
class _TouchingDirectory implements Directory {
  _TouchingDirectory(this._inner, this._onAfterList);

  final Directory _inner;
  final Future<void> Function() _onAfterList;
  bool _touched = false;

  @override
  String get path => _inner.path;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Future<bool> exists() => _inner.exists();

  @override
  FileStat statSync() => _inner.statSync();

  @override
  Future<FileStat> stat() => _inner.stat();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    await for (final entity in _inner.list(
      recursive: recursive,
      followLinks: followLinks,
    )) {
      yield entity;
    }
    if (!_touched) {
      _touched = true;
      await _onAfterList();
    }
  }

  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => _inner.listSync(recursive: recursive, followLinks: followLinks);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'unexpected Directory call: ${invocation.memberName}',
  );
}

final class _TouchingIoOverrides extends IOOverrides {
  _TouchingIoOverrides(this.targetPath, this.onAfterList);

  final String targetPath;
  final Future<void> Function() onAfterList;

  @override
  Directory createDirectory(String path) {
    final real = IOOverrides.runWithIOOverrides(
      () => Directory(path),
      _NoopIoOverrides(),
    );
    if (p.equals(p.normalize(p.absolute(path)), targetPath)) {
      return _TouchingDirectory(real, onAfterList);
    }
    return real;
  }
}

/// Wraps `Directory(target)` so one `list()` call fails like an unreadable
/// directory while every other operation stays live.
class _FailingListDirectory implements Directory {
  _FailingListDirectory(this._inner, this._shouldFail);

  final Directory _inner;
  final bool Function() _shouldFail;

  @override
  String get path => _inner.path;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Future<bool> exists() => _inner.exists();

  @override
  FileStat statSync() => _inner.statSync();

  @override
  Future<FileStat> stat() => _inner.stat();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) {
    if (_shouldFail()) {
      return Stream<FileSystemEntity>.error(
        FileSystemException('listing denied', _inner.path),
      );
    }
    return _inner.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => _inner.listSync(recursive: recursive, followLinks: followLinks);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'unexpected Directory call: ${invocation.memberName}',
  );
}

final class _FailingListIoOverrides extends IOOverrides {
  _FailingListIoOverrides(this.targetPath, this.shouldFail);

  final String targetPath;
  final bool Function() shouldFail;

  @override
  Directory createDirectory(String path) {
    final real = IOOverrides.runWithIOOverrides(
      () => Directory(path),
      _NoopIoOverrides(),
    );
    if (p.equals(p.normalize(p.absolute(path)), targetPath)) {
      return _FailingListDirectory(real, shouldFail);
    }
    return real;
  }
}

class _FakeBle extends BleService {
  final StreamController<bool> _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => const Stream<DecodedPacket>.empty();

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
    if (!_connection.isClosed) await _connection.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final _progress = StreamController<ExportProgress>.broadcast();
  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = Duration.zero,
    Future<void> Function()? onConfigured,
  }) async {
    return endpoint;
  }

  @override
  Future<void> cancel() async {}

  Future<void> close() => _progress.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_facts_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _removeTestRoot(_root);
  });

  setUp(() async {
    await _drain(AppSettingsStore.debugDrainPendingWrites());
    await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
    try {
      if (_root.exportsDir.existsSync()) {
        _root.exportsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
    try {
      if (_root.settingsFile.existsSync()) _root.settingsFile.deleteSync();
    } catch (_) {}
    try {
      final provenance = File(_provenancePath);
      if (provenance.existsSync()) provenance.deleteSync();
    } catch (_) {}
  });

  tearDown(() async {
    await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
  });

  test(
    'a write racing the catalogue load scan does not drop the listed recordings',
    () async {
      final idA = _newFileId();
      final idB = _newFileId();
      final pathA = _writeOpus(idA, fill: 0x11);
      final pathB = _writeOpus(idB, fill: 0x22);
      final provenance = ExportProvenanceIndex(
        enabled: true,
        debugFile: _provenancePath,
      );
      await provenance.load();
      void seed(String path, int identity) {
        final stat = File(path).statSync();
        provenance.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: identity,
          sourceVersion: 1,
          sourceBytes: stat.size,
          deviceId: 'device-a',
          bytes: stat.size,
          modifiedUs: stat.modified.microsecondsSinceEpoch,
          changedUs: stat.changed.microsecondsSinceEpoch,
          sampleDigest: '0' * 32,
        );
      }

      seed(pathA, 1);
      seed(pathB, 2);
      final c = _controller(exportProvenance: provenance);
      c.files = [_entry(idA), _entry(idB)];
      final exportsDir = _root.exportsDir;
      final partPath = p.join(exportsDir.path, '${idB + 9}.opus.part');
      // The controller can start unrelated async work inside the override's
      // zone that outlives this call (e.g. a storage-usage refresh). Disarm
      // the write once the refresh has returned so a later list() of a leaked
      // wrapper cannot touch the next fixture.
      var armed = true;
      await IOOverrides.runWithIOOverrides(() async {
        await c.refreshLocalFiles();
      }, _TouchingIoOverrides(
        p.normalize(p.absolute(exportsDir.path)),
        () async {
          if (!armed) return;
          // A concurrent transfer or sidecar write changes the directory
          // stamp after the listing entries were produced.
          await Future<void>.delayed(const Duration(milliseconds: 5));
          if (!armed) return;
          await File(partPath).writeAsBytes(const <int>[1, 2, 3], flush: true);
        },
      ));
      armed = false;
      expect(File(partPath).existsSync(), isTrue);
      expect(File(pathA).existsSync(), isTrue);
      expect(File(pathB).existsSync(), isTrue);
      expect(c.localLibraryLoaded, isTrue);
      expect(c.localLibraryLoadFailed, isFalse);
      expect(
        c.exportedPaths,
        unorderedEquals(<String>[pathA, pathB]),
        reason: 'a mid-scan write must not discard the files already listed',
      );
      expect(c.localPathsByFileId[idA], pathA);
      expect(c.localPathsByFileId[idB], pathB);
      expect(
        provenance.recordFor(pathA),
        isNotNull,
        reason: 'a mid-scan write must not prune provenance of existing files',
      );
      expect(provenance.recordFor(pathB), isNotNull);
    },
  );

  test(
    'a catalogue load that aborts does not discard an in-flight reconciliation',
    () async {
      final id = _newFileId();
      final path = _writeOpus(id);
      Completer<void>? gate;
      Completer<void>? hookEntered;
      final c = _controller(
        localFactsScanHook: () async {
          final g = gate;
          if (g == null) return;
          final entered = hookEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          await g.future;
        },
      );
      c.files = [_entry(id)];
      await c.refreshLocalFiles();
      expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);

      // The file shrinks in place, so the directory stamp does not move.
      final modified = File(path).lastModifiedSync().add(
        const Duration(seconds: 2),
      );
      _truncateInPlace(path, 80, modified: modified);

      gate = Completer<void>();
      hookEntered = Completer<void>();
      final reconcile = c.reconcileLocalFileFactsForTesting();
      expect(
        await _completes(hookEntered),
        isTrue,
        reason: 'the reconciliation never reached its scan hook',
      );
      // The reconciliation has already listed the 80-byte file. While it is
      // paused, a catalogue load hits an unreadable directory and aborts.
      var failList = true;
      await IOOverrides.runWithIOOverrides(() async {
        await c.refreshLocalFiles();
      }, _FailingListIoOverrides(
        p.normalize(p.absolute(_root.exportsDir.path)),
        () => failList,
      ));
      failList = false;
      expect(
        c.localLibraryLoadFailed,
        isTrue,
        reason: 'the catalogue load was expected to abort on the listing error',
      );
      gate.complete();
      await reconcile;
      expect(c.localFactsReconcileCountForTesting, 1);
      expect(
        c.localCopyView().statusFor(id),
        LocalCopyStatus.missing,
        reason:
            'the completed reconciliation observed the truncated file and its '
            'result must not be superseded by a load that failed to list',
      );
    },
  );

  test(
    'the Wi-Fi prepare window turns busy synchronously for a small selection',
    () async {
      final id = _newFileId();
      final wifi = _FakeWifi();
      addTearDown(wifi.close);
      final c = _controller(wifi: wifi);
      c.files = [_entry(id)];
      final pending = c.beginWifiExport();
      final phaseAtEntry = c.phase;
      final endpoint = await pending;
      await c.cancelWifiExport();
      expect(endpoint, isNotNull);
      expect(
        phaseAtEntry,
        AppPhase.busy,
        reason:
            'a fresh pass over at most 8 entries must not yield before the '
            'prepare window marks the controller busy',
      );
    },
  );
}
