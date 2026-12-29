// Per-file classification of a Wi-Fi export copy problem: exact owned copies
// are complete, wrong bytes/durations are integrity failures, unusable shapes
// are missingOrUnusable and unconfirmed ownership is its own status (never
// folded into the integrity wording). A bound owner overrides the live owner.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_SilentBle> _bles = <_SilentBle>[];
int _fileIdCounter = 0;
int _indexCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_export_copy_problem_');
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
  });

  tearDown(() async {
    for (final c in _controllers) {
      try {
        c.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final ble in _bles) {
      try {
        await ble.dispose();
      } catch (_) {}
    }
    _bles.clear();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('an exact owned .opus is complete', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final entry = _entry(id);
    final index = await _loadedIndex();
    _recordOwned(index, path, deviceId: 'dev-a');
    final c = _controller(index, activeId: 'dev-a');
    expect(
      await c.localExportCopyProblemForTesting(entry, path),
      isNull,
      reason: 'a byte-exact .opus recorded for the active device is complete',
    );

    final wavId = _newFileId();
    final wavPath = _writeWav(wavId, durationMs: 20);
    final wavEntry = _entry(wavId);
    _recordOwned(index, wavPath, deviceId: 'dev-a');
    expect(
      await c.localExportCopyProblemForTesting(wavEntry, wavPath),
      isNull,
      reason: 'a WAV of the matching duration recorded for the active device is complete',
    );
  });

  test(
    'truncated .opus and wrong-duration .wav are integrity failures',
    () async {
      final index = await _loadedIndex();
      final c = _controller(index, activeId: 'dev-a');

      final opusId = _newFileId();
      final truncated = _writeOpus(opusId, bytes: 159);
      _recordOwned(index, truncated, deviceId: 'dev-a');
      expect(
        await c.localExportCopyProblemForTesting(_entry(opusId), truncated),
        WifiExportFileStatus.integrityFailed,
        reason: 'one byte short of the manifest is a truncated recording',
      );

      final wavId = _newFileId();
      final wrongWav = _writeWav(wavId, durationMs: 40);
      _recordOwned(index, wrongWav, deviceId: 'dev-a');
      expect(
        await c.localExportCopyProblemForTesting(_entry(wavId), wrongWav),
        WifiExportFileStatus.integrityFailed,
        reason: 'a WAV describing 40 ms for a 20 ms manifest is not exact',
      );
    },
  );

  test('missing, empty, .opus.bin, unknown suffix and zero payload are missingOrUnusable', () async {
    final index = await _loadedIndex();
    final c = _controller(index, activeId: 'dev-a');

    final missingId = _newFileId();
    final missingPath = p.join(_exportsDir().path, '$missingId.opus');
    expect(
      await c.localExportCopyProblemForTesting(_entry(missingId), missingPath),
      WifiExportFileStatus.missingOrUnusable,
      reason: 'a path that does not exist has no facts',
    );

    final emptyId = _newFileId();
    final emptyPath = _writeOpus(emptyId, bytes: 0);
    expect(
      await c.localExportCopyProblemForTesting(_entry(emptyId), emptyPath),
      WifiExportFileStatus.missingOrUnusable,
      reason: 'an empty file is not a usable local recording',
    );

    final binId = _newFileId();
    final binPath = _writeFile('$binId.opus.bin', 160);
    expect(
      await c.localExportCopyProblemForTesting(_entry(binId), binPath),
      WifiExportFileStatus.missingOrUnusable,
      reason:
          '.opus.bin is an encrypted fallback artifact, not a usable recording',
    );

    final unknownId = _newFileId();
    final unknownPath = _writeFile('$unknownId.ogg', 160);
    expect(
      await c.localExportCopyProblemForTesting(_entry(unknownId), unknownPath),
      WifiExportFileStatus.missingOrUnusable,
      reason: 'a suffix other than .opus or .wav is never a usable local copy',
    );

    final zeroId = _newFileId();
    final zeroPath = _writeOpus(zeroId);
    expect(
      await c.localExportCopyProblemForTesting(
        _entry(zeroId, sizeBytes: 0),
        zeroPath,
      ),
      WifiExportFileStatus.missingOrUnusable,
      reason: 'a zero-length manifest can never prove a local copy complete',
    );
  });

  test('foreign, ownerless, mismatched and unsettled ownership are ownershipUnconfirmed', () async {
    final index = await _loadedIndex();
    final c = _controller(index, activeId: 'dev-a');

    // Exact bytes, but the record belongs to another device.
    final foreignId = _newFileId();
    final foreignPath = _writeOpus(foreignId);
    _recordOwned(index, foreignPath, deviceId: 'dev-b');
    expect(
      await c.localExportCopyProblemForTesting(_entry(foreignId), foreignPath),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'a foreign record never owns this device\'s copy',
    );

    // Exact bytes, but the record names no device.
    final ownerlessId = _newFileId();
    final ownerlessPath = _writeOpus(ownerlessId);
    _recordOwned(index, ownerlessPath, deviceId: null);
    expect(
      await c.localExportCopyProblemForTesting(
        _entry(ownerlessId),
        ownerlessPath,
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'an ownerless record is evidence for no device',
    );

    // Exact bytes, but the recorded sample digest differs from the file.
    final digestId = _newFileId();
    final digestPath = _writeOpus(digestId);
    _recordOwned(
      index,
      digestPath,
      deviceId: 'dev-a',
      modifiedUsDelta: 1,
      sampleDigest: 'deadbeefdeadbeefdeadbeefdeadbeef',
    );
    expect(
      await c.localExportCopyProblemForTesting(_entry(digestId), digestPath),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'a record whose content digest differs from disk is not ownership evidence',
    );

    // Exact bytes, but the recorded length differs from the file.
    final lengthId = _newFileId();
    final lengthPath = _writeOpus(lengthId);
    _recordOwned(index, lengthPath, deviceId: 'dev-a', bytesOverride: 100);
    expect(
      await c.localExportCopyProblemForTesting(_entry(lengthId), lengthPath),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason:
          'a record whose length differs from disk is not ownership evidence',
    );

    // Unrecorded file while the provenance index failed to load.
    final corruptFile = _indexFile();
    corruptFile.parent.createSync(recursive: true);
    corruptFile.writeAsStringSync('{not a provenance document', flush: true);
    final failedIndex = ExportProvenanceIndex(
      enabled: true,
      debugFile: corruptFile,
    );
    await failedIndex.load();
    expect(
      failedIndex.loadFailed,
      isTrue,
      reason: 'the corrupt index fails closed',
    );
    final failedController = _controller(failedIndex, activeId: 'dev-a');
    final unrecordedId = _newFileId();
    final unrecordedPath = _writeOpus(unrecordedId);
    expect(
      await failedController.localExportCopyProblemForTesting(
        _entry(unrecordedId),
        unrecordedPath,
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason:
          'an unrecorded file is never adopted while the index failed to load',
    );

    // Unrecorded file with two known devices: legacy adoption is refused.
    final twoKnownIndex = await _loadedIndex();
    final twoKnownId = _newFileId();
    final twoKnownPath = _writeOpus(twoKnownId);
    final twoKnown = _controller(
      twoKnownIndex,
      activeId: 'dev-a',
      lastKnownId: 'dev-b',
    );
    expect(
      await twoKnown.localExportCopyProblemForTesting(
        _entry(twoKnownId),
        twoKnownPath,
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'an unrecorded legacy file is evidence for no device when two devices are known',
    );
  });

  test('an explicit owner overrides the live owner', () async {
    final index = await _loadedIndex();
    final ownedId = _newFileId();
    final ownedPath = _writeOpus(ownedId);
    _recordOwned(index, ownedPath, deviceId: 'dev-a');
    final foreignId = _newFileId();
    final foreignPath = _writeOpus(foreignId);
    _recordOwned(index, foreignPath, deviceId: 'dev-b');
    final c = _controller(index, activeId: 'dev-a');

    expect(
      await c.localExportCopyProblemForTesting(_entry(ownedId), ownedPath),
      isNull,
      reason:
          'the live owner still owns its exact file when no device is passed',
    );

    expect(
      await c.localExportCopyProblemForTesting(
        _entry(ownedId),
        ownedPath,
        device: (id: 'mac:11:22:33:44:55:66'),
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'an explicit bound owner that differs from the live owner is enforced',
    );

    expect(
      await c.localExportCopyProblemForTesting(
        _entry(foreignId),
        foreignPath,
        device: (id: null),
      ),
      isNull,
      reason: 'nothing bound accepts ownership even for a foreign record',
    );

    expect(
      await c.localExportCopyProblemForTesting(
        _entry(foreignId),
        foreignPath,
        device: (id: 'dev-b'),
      ),
      isNull,
      reason: 'an explicit owner matching the record owner is accepted',
    );

    expect(
      await c.localExportCopyProblemForTesting(
        _entry(ownedId),
        ownedPath,
        device: (id: 'dev-b'),
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'the live owner does not overrule an explicit different owner',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int fileId, {int sizeBytes = 20}) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: sizeBytes);

Directory _exportsDir() => _root.exportsDir..createSync(recursive: true);

File _indexFile() => File(
  p.join(
    _root.root.path,
    AppPaths.appDirName,
    'export_provenance_${_indexCounter++}.json',
  ),
);

Future<ExportProvenanceIndex> _loadedIndex() async {
  final index = ExportProvenanceIndex(enabled: true, debugFile: _indexFile());
  await index.load();
  return index;
}

String _writeOpus(
  int fileId, {
  int bytes = 160,
  int fill = 0x11,
  String? name,
}) {
  final path = p.join(_exportsDir().path, name ?? '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

String _writeFile(String name, int bytes, {int fill = 0x22}) {
  final path = p.join(_exportsDir().path, name);
  File(path).writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

String _writeWav(int fileId, {required int durationMs}) {
  final path = p.join(_exportsDir().path, '$fileId.wav');
  File(path).writeAsBytesSync(_wavBytes(durationMs));
  return path;
}

ExportProvenanceRecord _recordOwned(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
  int? bytesOverride,
  int? modifiedUsDelta,
  String? sampleDigest,
}) {
  final length = File(path).lengthSync();
  final fingerprint = LocalFileFingerprint.capture(
    path,
    expectedLength: length,
  )!;
  return index.recordVerified(
    path: path,
    role: path.endsWith('.wav') ? ExportFileRole.wav : ExportFileRole.opus,
    origin: ExportOrigin.wifi,
    identity: index.allocateIdentity(),
    sourceVersion: 1,
    sourceBytes: length,
    deviceId: deviceId,
    bytes: bytesOverride ?? length,
    modifiedUs: fingerprint.modifiedUs + (modifiedUsDelta ?? 0),
    changedUs: fingerprint.changedUs + (modifiedUsDelta ?? 0),
    sampleDigest: sampleDigest ?? fingerprint.sampleDigest,
  );
}

RecorderController _controller(
  ExportProvenanceIndex index, {
  required String activeId,
  String? lastKnownId,
}) {
  final ble = _SilentBle();
  _bles.add(ble);
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: index,
    audioProfileSink: (_) async {},
  );
  c
    ..autoRealtime = false
    ..activeDevice = _device(activeId);
  if (lastKnownId != null) c.lastKnownDevice = _device(lastKnownId);
  _controllers.add(c);
  return c;
}

Uint8List _wavBytes(int durationMs) {
  const sampleRate = 48000;
  const channels = 1;
  const bits = 16;
  const byteRate = sampleRate * channels * bits ~/ 8; // 96000
  final dataLength = byteRate * durationMs ~/ 1000;
  final data = ByteData(44 + dataLength);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, byteRate, Endian.little);
  data.setUint16(32, channels * bits ~/ 8, Endian.little);
  data.setUint16(34, bits, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, dataLength, Endian.little);
  return data.buffer.asUint8List();
}

class _SilentBle extends FakeBleServiceBase {
  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}
