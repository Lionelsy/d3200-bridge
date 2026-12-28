// Concurrency and failure-injection regressions for the local-file facts
// index: a catalogue load racing a background reconciliation whose scan hook
// aborts, and a second directory stat failure during the catalogue scan.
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

/// A file id well after "now" so timestamp-shaped gates accept it.
int _newFileId() {
  final seconds = DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: 20);

String get _provenancePath => p.join(_root.root.path, 'provenance_rerev.json');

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

RecorderController _controller({
  DateTime Function()? clock,
  Future<void> Function()? localExportScanHook,
  Future<void> Function()? localFactsScanHook,
  ExportProvenanceIndex? exportProvenance,
}) {
  final fakeBle = _FakeBle();
  final c = RecorderController(
    loadPersistedState: false,
    ble: fakeBle,
    exportProvenance: exportProvenance,
    audioProfileSink: (_) async {},
    clock: clock,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
    localExportScanHook: localExportScanHook,
    localFactsScanHook: localFactsScanHook,
  );
  c
    ..connected = true
    ..encryptReady = true
    ..bound = false
    ..autoRealtime = false
    ..phase = AppPhase.ready;
  addTearDown(() async {
    c.dispose();
    await fakeBle.dispose();
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });
  return c;
}

final class _NoopIoOverrides extends IOOverrides {}

/// Wraps `Directory(target)` so the second `stat()` fails after the listing
/// was produced.
class _SecondStatFailingDirectory implements Directory {
  _SecondStatFailingDirectory(this._inner, this._armed);

  final Directory _inner;
  final bool Function() _armed;
  int statCalls = 0;

  @override
  String get path => _inner.path;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Future<bool> exists() => _inner.exists();

  @override
  FileStat statSync() => _inner.statSync();

  @override
  Future<FileStat> stat() async {
    statCalls++;
    if (_armed() && statCalls >= 2) {
      throw const FileSystemException('stat failed');
    }
    return _inner.stat();
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => _inner.list(recursive: recursive, followLinks: followLinks);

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

final class _SecondStatFailingIoOverrides extends IOOverrides {
  _SecondStatFailingIoOverrides(this.targetPath, this.armed)
    : wrapper = _SecondStatFailingDirectory(
        IOOverrides.runWithIOOverrides(
          () => Directory(targetPath),
          _NoopIoOverrides(),
        ),
        armed,
      );

  final String targetPath;
  final bool Function() armed;
  final _SecondStatFailingDirectory wrapper;

  @override
  Directory createDirectory(String path) {
    if (p.equals(p.normalize(p.absolute(path)), targetPath)) return wrapper;
    return IOOverrides.runWithIOOverrides(
      () => Directory(path),
      _NoopIoOverrides(),
    );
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_facts_rerev_');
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
    'a catalogue load racing an aborted background reconciliation still '
    'publishes its listing',
    () async {
      final id = _newFileId();
      final path = _writeOpus(id);
      var now = DateTime(2026, 12, 28, 12);
      Completer<void>? loadGate;
      Completer<void>? loadEntered;
      Completer<void>? hookEntered;
      var failHook = false;
      final c = _controller(
        clock: () => now,
        localExportScanHook: () async {
          final g = loadGate;
          if (g == null) return;
          final entered = loadEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          await g.future;
        },
        localFactsScanHook: () async {
          if (!failHook) return;
          final entered = hookEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          throw StateError('scan hook aborted');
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

      // Load scan 1 (older scan id) lists the 80-byte file and waits at the
      // export scan hook before publishing.
      loadGate = Completer<void>();
      loadEntered = Completer<void>();
      final load = c.refreshLocalFiles();
      expect(
        await _completes(loadEntered),
        isTrue,
        reason: 'the catalogue load never reached its scan hook',
      );

      // Advance past the success time-to-live so the next read schedules a
      // background reconciliation (newer scan id, same epoch).
      now = now.add(const Duration(seconds: 6));
      hookEntered = Completer<void>();
      failHook = true;
      expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
      expect(
        await _completes(hookEntered),
        isTrue,
        reason: 'the scheduled reconciliation never reached its scan hook',
      );
      expect(
        await _waitFor(() => !c.localFileFactsPending),
        isTrue,
        reason: 'the aborted reconciliation did not finish',
      );
      expect(c.localFactsReconcileCountForTesting, 0);

      // The load resumes and publishes the listing it observed.
      failHook = false;
      loadGate.complete();
      await load;

      final status = c.localCopyView().statusFor(id);
      // Drain any follow-up reconciliation the read may have scheduled so no
      // background work outlives the test.
      await _waitFor(() => !c.localFileFactsPending);
      expect(
        status,
        LocalCopyStatus.missing,
        reason:
            'the load listed the truncated file; a background reconciliation '
            'whose scan hook aborted must not keep the directory reservation',
      );
    },
  );

  test(
    'a second directory stat failure during the catalogue scan keeps the '
    'listed recordings and their provenance',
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
      var armed = true;
      final overrides = _SecondStatFailingIoOverrides(
        p.normalize(p.absolute(exportsDir.path)),
        () => armed,
      );
      await IOOverrides.runWithIOOverrides(() async {
        await c.refreshLocalFiles();
      }, overrides);
      armed = false;
      expect(overrides.wrapper.statCalls, greaterThanOrEqualTo(2));
      expect(c.localLibraryLoaded, isTrue);
      expect(c.localLibraryLoadFailed, isFalse);
      expect(
        c.exportedPaths,
        unorderedEquals(<String>[pathA, pathB]),
        reason:
            'a failed second directory stat must not discard the files '
            'already listed',
      );
      expect(c.localPathsByFileId[idA], pathA);
      expect(c.localPathsByFileId[idB], pathB);
      expect(
        provenance.recordFor(pathA),
        isNotNull,
        reason:
            'a failed second directory stat must not prune provenance of '
            'existing files',
      );
      expect(provenance.recordFor(pathB), isNotNull);
    },
  );
}
