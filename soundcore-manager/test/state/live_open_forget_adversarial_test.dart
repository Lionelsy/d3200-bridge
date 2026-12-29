// Adversarial tests: a fresh live open recreates the canonical export path of
// its file id, so the previous take's provenance record must not survive into
// the new take. A first open, a resumed take and a late checkpoint must keep
// or rebuild the right record.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_live_open_forget_');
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
    'a first open of a new file id creates the record and keeps its identity '
    'through the final checkpoint',
    () async {
      final index = await _newIndex();
      final c = await _controller(index);
      final id = _newFileId();
      final path = p.join(_root.exportsDir.path, '$id.opus');
      _writeBytes(path, 160, 0x11);

      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: id,
          path: path,
          bytesReceived: 160,
          takeToken: 11,
        ),
      );
      final opened = index.recordFor(path);
      expect(opened, isNotNull, reason: 'the fresh open created a record');
      expect(opened!.origin, ExportOrigin.live);
      expect(opened.fileId, id);
      expect(opened.liveToken, 11);
      expect(opened.deviceId, _ownerA);
      expect(opened.sourceVersion, 1);
      expect(opened.bytes, 160);
      expect(opened.sourceBytes, 160);
      final openedFp = LocalFileFingerprint.capture(path, expectedLength: 160);
      expect(openedFp, isNotNull);
      expect(opened.sampleDigest, openedFp!.sampleDigest);
      expect(opened.identity, greaterThanOrEqualTo(1));

      // The take appends more audio and finishes.
      _writeBytes(path, 320, 0x11);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          fileId: id,
          path: path,
          bytesReceived: 320,
          finalizeReason: 'stop',
          takeToken: 11,
        ),
      );
      final done = index.recordFor(path);
      expect(done, isNotNull);
      expect(done!.identity, opened.identity, reason: 'same take, same id');
      expect(done.sourceVersion, 1);
      expect(done.origin, ExportOrigin.live);
      expect(done.bytes, 320);
      expect(done.sourceBytes, 320);
      expect(done.liveToken, 11);
      final doneFp = LocalFileFingerprint.capture(path, expectedLength: 320);
      expect(doneFp, isNotNull);
      expect(done.sampleDigest, doneFp!.sampleDigest);
    },
  );

  test('a fresh open of a reused file id forgets the previous take record and '
      'does not inherit its identity, version or bytes', () async {
    final index = await _newIndex();
    final c = await _controller(index);
    final id = _newFileId();
    final path = p.join(_root.exportsDir.path, '$id.opus');
    final wavPath = p.join(_root.exportsDir.path, '$id.wav');

    _writeBytes(path, 160, 0x11);
    _writeBytes(wavPath, 200, 0x55);
    final oldFp = LocalFileFingerprint.capture(path, expectedLength: 160);
    expect(oldFp, isNotNull);
    final oldIdentity = index.allocateIdentity();
    index.recordVerified(
      path: path,
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: oldIdentity,
      sourceVersion: 4,
      sourceBytes: 160,
      deviceId: _ownerA,
      bytes: 160,
      modifiedUs: oldFp!.modifiedUs,
      changedUs: oldFp.changedUs,
      sampleDigest: oldFp.sampleDigest,
    );
    final wavFp = LocalFileFingerprint.capture(wavPath, expectedLength: 200);
    expect(wavFp, isNotNull);
    final oldWav = index.recordDerivative(
      path: wavPath,
      origin: ExportOrigin.wifi,
      identity: oldIdentity,
      sourceVersion: 4,
      sourceBytes: 160,
      deviceId: _ownerA,
      bytes: 200,
      modifiedUs: wavFp!.modifiedUs,
      changedUs: wavFp.changedUs,
      sampleDigest: wavFp.sampleDigest,
    );

    // The new take recreates the canonical path with new bytes.
    _writeBytes(path, 160, 0x22);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 160,
        takeToken: 22,
      ),
    );
    final fresh = index.recordFor(path);
    expect(fresh, isNotNull, reason: 'the new take has its own record');
    expect(fresh!.origin, ExportOrigin.live);
    expect(fresh.fileId, id);
    expect(fresh.liveToken, 22);
    expect(fresh.deviceId, _ownerA);
    expect(fresh.sourceVersion, 1);
    expect(fresh.bytes, 160);
    expect(fresh.sourceBytes, 160);
    expect(
      fresh.identity,
      isNot(oldIdentity),
      reason: 'the previous take identity is not inherited',
    );
    expect(fresh.identity, greaterThan(oldIdentity));
    final newFp = LocalFileFingerprint.capture(path, expectedLength: 160);
    expect(newFp, isNotNull);
    expect(
      fresh.sampleDigest,
      newFp!.sampleDigest,
      reason: 'the record describes the new bytes, not the old ones',
    );
    expect(fresh.sampleDigest, isNot(oldFp.sampleDigest));
    expect(fresh.modifiedUs, newFp.modifiedUs);

    final wavAfter = index.recordFor(wavPath);
    expect(wavAfter, isNotNull);
    expect(wavAfter!.identity, oldWav.identity);
    expect(wavAfter.sourceVersion, oldWav.sourceVersion);
    expect(
      wavAfter.identity,
      lessThan(fresh.identity),
      reason: 'the old WAV keeps the old identity and is outranked',
    );
  });

  test('a fresh open whose file is not yet readable forgets the old record and '
      'a later checkpoint creates the correct new record', () async {
    final index = await _newIndex();
    final c = await _controller(index);
    final id = _newFileId();
    final path = p.join(_root.exportsDir.path, '$id.opus');

    _writeBytes(path, 160, 0x11);
    final oldFp = LocalFileFingerprint.capture(path, expectedLength: 160);
    expect(oldFp, isNotNull);
    final oldIdentity = index.allocateIdentity();
    index.recordVerified(
      path: path,
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: oldIdentity,
      sourceVersion: 2,
      sourceBytes: 160,
      deviceId: _ownerA,
      bytes: 160,
      modifiedUs: oldFp!.modifiedUs,
      changedUs: oldFp.changedUs,
      sampleDigest: oldFp.sampleDigest,
    );

    // The fresh open arrives before the new file exists on disk.
    File(path).deleteSync();
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 160,
        takeToken: 33,
      ),
    );
    expect(
      index.recordFor(path),
      isNull,
      reason: 'the stale record of the recreated path is dropped',
    );

    // A later state finds the new bytes.
    _writeBytes(path, 320, 0x44);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 320,
        takeToken: 33,
      ),
    );
    final opened = index.recordFor(path);
    expect(opened, isNotNull, reason: 'the later state creates the record');
    expect(opened!.origin, ExportOrigin.live);
    expect(opened.liveToken, 33);
    expect(opened.fileId, id);
    expect(opened.deviceId, _ownerA);
    expect(opened.identity, isNot(oldIdentity));
    expect(opened.sourceVersion, 1);
    expect(opened.bytes, 320);
    expect(opened.sourceBytes, 320);
    final fp = LocalFileFingerprint.capture(path, expectedLength: 320);
    expect(fp, isNotNull);
    expect(opened.sampleDigest, fp!.sampleDigest);

    // The final checkpoint keeps the new record.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: id,
        path: path,
        bytesReceived: 320,
        finalizeReason: 'stop',
        takeToken: 33,
      ),
    );
    final done = index.recordFor(path);
    expect(done, isNotNull);
    expect(done!.identity, opened.identity);
    expect(done.sourceVersion, 1);
    expect(done.bytes, 320);
    expect(done.sampleDigest, fp.sampleDigest);
  });

  test('a resumed take keeps the existing record identity and version and '
      'checkpoints its final bytes', () async {
    final index = await _newIndex();
    final c = await _controller(index);
    final id = _newFileId();
    final path = p.join(_root.exportsDir.path, '$id.opus');
    _writeBytes(path, 160, 0x11);
    final fp = LocalFileFingerprint.capture(path, expectedLength: 160);
    expect(fp, isNotNull);
    final opened = index.recordLiveOpen(
      path: path,
      fileId: id,
      deviceId: _ownerA,
      liveToken: 5,
      bytes: 160,
      sourceVersion: 1,
      sourceBytes: 160,
      modifiedUs: fp!.modifiedUs,
      changedUs: fp.changedUs,
      sampleDigest: fp.sampleDigest,
    );

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 160,
        resumedSession: true,
        takeToken: 6,
      ),
    );
    final resumed = index.recordFor(path);
    expect(resumed, isNotNull);
    expect(
      resumed!.identity,
      opened.identity,
      reason: 'a resumed take continues the same recording identity',
    );
    expect(resumed.sourceVersion, opened.sourceVersion);
    expect(resumed.origin, ExportOrigin.live);
    expect(resumed.liveToken, 6);
    expect(resumed.bytes, 160);

    _writeBytes(path, 320, 0x11);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: id,
        path: path,
        bytesReceived: 320,
        finalizeReason: 'stop',
        takeToken: 6,
      ),
    );
    final done = index.recordFor(path);
    expect(done, isNotNull);
    expect(done!.identity, opened.identity);
    expect(done.sourceVersion, opened.sourceVersion);
    expect(done.bytes, 320);
    expect(done.sourceBytes, 320);
    final doneFp = LocalFileFingerprint.capture(path, expectedLength: 320);
    expect(doneFp, isNotNull);
    expect(done.sampleDigest, doneFp!.sampleDigest);
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 17000 + _idCounter++;
}

Future<ExportProvenanceIndex> _newIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(_root.root.path, 'prov_live_open_${_indexCounter++}.json'),
    ),
  );
  _indexes.add(index);
  await index.load();
  return index;
}

Future<RecorderController> _controller(ExportProvenanceIndex index) async {
  final ble = _IdleBle();
  _bles.add(ble);
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    wavConverter: (path) async => path,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    persistedDeviceLoader: () async =>
        (bound: true, device: _device(_rawA, mac: _macA), info: null),
    deviceDeletePreStartWait: const Duration(milliseconds: 50),
    deviceDeleteFlushDelay: const Duration(milliseconds: 10),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  _controllers.add(c);
  c.autoRealtime = false;
  await c.settleOwnershipMigrationsForTesting();
  return c;
}

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

void _writeBytes(String path, int length, int fill) {
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(List<int>.filled(length, fill), flush: true);
}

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
    final dir = _root.exportsDir;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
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
