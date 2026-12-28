// Adversarial regression tests for legacy export adoption and the
// local-file facts index.
//
// Every fixture is a private temporary root with in-memory transports; no
// device, socket or fixed port is involved.

import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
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

RecorderController _controller({
  ExportProvenanceIndex? index,
  PersistedDeviceLoader? persistedDeviceLoader,
}) {
  final fakeBle = _FakeBle();
  final c = RecorderController(
    loadPersistedState: false,
    ble: fakeBle,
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
    await fakeBle.dispose();
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await _installTestRoot('anker_local_adoption_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    lookupAppLocalizations(const Locale('zh'));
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

  test(
      'a finished live-session state does not block legacy adoption of an '
      'exact local file', () async {
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: _root.provenanceFile,
    );
    final controlId = _newFileId();
    final liveId = _newFileId();
    final controlPath = _writeOpus(controlId);
    final livePath = _writeOpus(liveId);
    final c = _controller(
      index: index,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'recorder-A' && index.isLoaded,
      reason: 'persisted device and provenance index load',
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.files = [_entry(controlId), _entry(liveId)];
    c.exportedPaths = [controlPath, livePath];
    c.localPathsByFileId[controlId] = controlPath;
    c.localPathsByFileId[liveId] = livePath;

    // Control: an unrecorded exact file is adopted by the display read while
    // the index is settled for the single known device.
    final control = c.localCopyStatusFor(_entry(controlId));
    expect(control, LocalCopyStatus.exact);
    expect(index.recordsForFileId(controlId), hasLength(1));

    // The controller keeps the last live-session state (inactive, with its
    // path) after a take finishes. A finished session no longer owns the
    // path: an unrecorded exact file there must still be adoptable.
    c.realtimeState = RealtimeStreamState(
      active: false,
      fileId: liveId,
      path: livePath,
      bytesReceived: 160,
      finalizeReason: 'done',
    );
    final live = c.localCopyStatusFor(_entry(liveId));
    expect(
      live,
      LocalCopyStatus.exact,
      reason: 'an inactive live-session state must not block legacy adoption',
    );
    expect(
      index.recordsForFileId(liveId),
      hasLength(1),
      reason: 'the exact file is adopted for the single known device',
    );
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
