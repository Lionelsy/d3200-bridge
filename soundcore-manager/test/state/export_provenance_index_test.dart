// Unit contract for the persistent local-export provenance index.
//
// The index is the single source of truth for which recording a local export
// file belongs to: its source device, its identity (recording generation), its
// source version and byte count, and the fingerprints that let a later session
// tell a verified file from another file of the same length at the same path.
// It is fail-closed: a damaged or unsupported file is never guessed at and is
// never overwritten.
//
// Everything here runs against private temporary directories and synthetic
// bytes. Nothing touches a device, a socket or a real export.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const int _fileId = 1700000123;
const String _digestA = '0123456789abcdef0123456789abcdef';
const String _digestB = 'fedcba9876543210fedcba9876543210';

String _norm(String path) => p.normalize(p.absolute(path));

String _opusPath(Directory dir, [int fileId = _fileId]) =>
    p.join(dir.path, '$fileId.opus');

String _wavPath(Directory dir, [int fileId = _fileId]) =>
    p.join(dir.path, '$fileId.wav');

Future<Directory> _tempDir(String prefix) async {
  final dir = await Directory.systemTemp.createTemp(prefix);
  addTearDown(() async {
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return dir;
}

Future<ExportProvenanceIndex> _enabledIndex(File file) async {
  final index = ExportProvenanceIndex(enabled: true, debugFile: file);
  await index.load();
  return index;
}

ExportProvenanceRecord _record(
  ExportProvenanceIndex index,
  String path, {
  int identity = 1,
  int sourceVersion = 1,
  int? sourceBytes,
  String? deviceId = 'DEV-A',
  ExportOrigin origin = ExportOrigin.ble,
  ExportFileRole role = ExportFileRole.opus,
  int bytes = 320,
  int modifiedUs = 111,
  int changedUs = 222,
  String sampleDigest = _digestA,
  int? liveToken,
}) {
  return index.recordVerified(
    path: path,
    role: role,
    origin: origin,
    identity: identity,
    sourceVersion: sourceVersion,
    sourceBytes: sourceBytes ?? bytes,
    deviceId: deviceId,
    bytes: bytes,
    modifiedUs: modifiedUs,
    changedUs: changedUs,
    sampleDigest: sampleDigest,
    liveToken: liveToken,
  );
}

List<Map<String, dynamic>> _recs(Map<String, dynamic> doc) =>
    (doc['records'] as List).cast<Map<String, dynamic>>();

Map<String, dynamic> _copy(Map<String, dynamic> doc) =>
    jsonDecode(jsonEncode(doc)) as Map<String, dynamic>;

/// Sets a POSIX permission mode on [path] and fails loudly when `chmod` does.
void _chmod(String mode, String path) {
  final result = Process.runSync('chmod', <String>[mode, path]);
  if (result.exitCode != 0) {
    fail('chmod $mode $path failed: ${result.stderr}');
  }
}

/// Produces one valid persisted document through the public write path so the
/// invalid-load cases below tamper with genuinely implementation-shaped JSON.
Future<Map<String, dynamic>> _savedDocument(Directory dir) async {
  final file = File(p.join(dir.path, 'export_provenance.json'));
  final index = await _enabledIndex(file);
  final target = File(_opusPath(dir));
  target.writeAsBytesSync(List<int>.generate(320, (i) => (i * 7 + 3) & 0xff));
  final fp = LocalFileFingerprint.capture(target.path, expectedLength: 320)!;
  final identity = index.allocateIdentity();
  index.recordVerified(
    path: target.path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: 320,
    deviceId: 'DEV-A',
    bytes: 320,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: _digestA,
  );
  await index.flush();
  await index.close();
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  group('disabled in-memory index', () {
    test('is loaded from construction and never reads or writes its debug file',
        () async {
      final dir = await _tempDir('prov_disabled_');
      final debugFile = File(p.join(dir.path, 'export_provenance.json'));
      debugFile.writeAsStringSync('{corrupt on disk');
      final before = debugFile.readAsBytesSync();

      final index = ExportProvenanceIndex(enabled: false, debugFile: debugFile);
      expect(index.enabled, isFalse);
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);

      final record = _record(index, _opusPath(dir));
      expect(record.identity, 1);
      expect(index.recordFor(_opusPath(dir)), isNotNull);

      final pending = index.load();
      expect(index.isLoaded, isTrue,
          reason: 'load without awaiting must already report loaded');
      await pending;
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(_opusPath(dir)), isNotNull,
          reason: 'load must keep records seeded before it');

      await index.flush();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await index.close();

      expect(debugFile.readAsBytesSync(), before,
          reason: 'a disabled index must never write its debug file');
      expect(File('${debugFile.path}.bak').existsSync(), isFalse);
      expect(File('${debugFile.path}.tmp').existsSync(), isFalse);
    });

    test('recordVerified stores every field and lookups normalize the path',
        () async {
      final dir = await _tempDir('prov_record_');
      final index = ExportProvenanceIndex(enabled: false);
      final rawPath = '${dir.path}/./nested/../$_fileId.opus';

      final record = index.recordVerified(
        path: rawPath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: 7,
        sourceVersion: 2,
        sourceBytes: 320,
        deviceId: 'DEV-A',
        bytes: 320,
        modifiedUs: 111,
        changedUs: 222,
        sampleDigest: _digestA,
        liveToken: 55,
      );

      expect(record.path, _norm(_opusPath(dir)));
      expect(record.fileId, _fileId);
      expect(record.role, ExportFileRole.opus);
      expect(record.origin, ExportOrigin.wifi);
      expect(record.identity, 7);
      expect(record.sourceVersion, 2);
      expect(record.sourceBytes, 320);
      expect(record.deviceId, 'DEV-A');
      expect(record.bytes, 320);
      expect(record.modifiedUs, 111);
      expect(record.changedUs, 222);
      expect(record.sampleDigest, _digestA);
      expect(record.liveToken, 55);

      expect(index.recordFor(rawPath), isNotNull);
      expect(index.recordFor(rawPath)!.identity, 7);
      expect(index.recordFor(_opusPath(dir))!.path, _norm(_opusPath(dir)));
      expect(index.recordsForFileId(_fileId), hasLength(1));
      expect(index.recordsForFileId(_fileId).single.identity, 7);
      expect(index.recordsForFileId(_fileId + 1), isEmpty);
      expect(index.recordFor(_opusPath(dir, _fileId + 1)), isNull);
      expect(index.knownDeviceIds, {'DEV-A'});
    });

    test('recordVerified replaces an existing record at the same path',
        () async {
      final dir = await _tempDir('prov_replace_');
      final index = ExportProvenanceIndex(enabled: false);
      final path = _opusPath(dir);
      _record(index, path, identity: 3, origin: ExportOrigin.ble);
      _record(
        index,
        path,
        identity: 4,
        origin: ExportOrigin.wifi,
        deviceId: 'DEV-B',
        sourceVersion: 2,
        bytes: 640,
        sampleDigest: _digestB,
      );

      expect(index.recordsForFileId(_fileId), hasLength(1));
      final stored = index.recordFor(path)!;
      expect(stored.identity, 4);
      expect(stored.origin, ExportOrigin.wifi);
      expect(stored.deviceId, 'DEV-B');
      expect(stored.sourceVersion, 2);
      expect(stored.sourceBytes, 640);
      expect(stored.bytes, 640);
      expect(stored.sampleDigest, _digestB);
      expect(index.knownDeviceIds, {'DEV-B'});
    });

    test('adoptLegacy registers identity zero, version one and the device',
        () async {
      final dir = await _tempDir('prov_adopt_');
      final index = ExportProvenanceIndex(enabled: false);
      expect(ExportProvenanceIndex.legacyIdentity, 0);
      final rawPath = '${dir.path}/./$_fileId.wav';

      final record = index.adoptLegacy(
        path: rawPath,
        fileId: _fileId,
        role: ExportFileRole.wav,
        deviceId: 'DEV-A',
        bytes: 128,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestB,
      );

      expect(record.path, _norm(_wavPath(dir)));
      expect(record.fileId, _fileId);
      expect(record.role, ExportFileRole.wav);
      expect(record.identity, ExportProvenanceIndex.legacyIdentity);
      expect(record.identity, 0);
      expect(record.sourceVersion, 1);
      expect(record.sourceBytes, 128);
      expect(record.bytes, 128);
      expect(record.origin, ExportOrigin.legacy);
      expect(record.deviceId, 'DEV-A');
      expect(record.modifiedUs, 11);
      expect(record.changedUs, 22);
      expect(record.sampleDigest, _digestB);
      expect(record.liveToken, isNull);
      expect(index.recordFor(rawPath), isNotNull);
      expect(index.knownDeviceIds, {'DEV-A'});
    });

    test('recordLiveOpen mints identities and checkpointLive keeps them',
        () async {
      final dir = await _tempDir('prov_live_');
      final index = ExportProvenanceIndex(enabled: false);
      final first = index.recordLiveOpen(
        path: _opusPath(dir),
        fileId: _fileId,
        deviceId: 'DEV-A',
        liveToken: 88,
        bytes: 160,
        sourceVersion: 1,
        sourceBytes: 160,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestA,
      );
      expect(first.identity, greaterThanOrEqualTo(1));
      expect(first.identity, isNot(ExportProvenanceIndex.legacyIdentity));
      expect(first.origin, ExportOrigin.live);
      expect(first.role, ExportFileRole.opus);
      expect(first.liveToken, 88);
      expect(first.fileId, _fileId);
      expect(first.deviceId, 'DEV-A');
      expect(first.bytes, 160);
      expect(first.sourceBytes, 160);
      expect(first.sourceVersion, 1);
      expect(first.path, _norm(_opusPath(dir)));

      final otherId = _fileId + 1;
      final second = index.recordLiveOpen(
        path: _opusPath(dir, otherId),
        fileId: otherId,
        deviceId: 'DEV-B',
        liveToken: 89,
        bytes: 160,
        sourceVersion: 1,
        sourceBytes: 160,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestA,
      );
      expect(second.identity, greaterThan(first.identity),
          reason: 'each live open mints a fresh identity');

      final nextBefore = index.nextIdentity;
      final absent = index.checkpointLive(
        path: _wavPath(dir),
        bytes: 10,
        sourceBytes: 10,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digestA,
      );
      expect(absent, isNull,
          reason: 'checkpointLive without a record must be a no-op');
      expect(index.recordFor(_wavPath(dir)), isNull);
      expect(index.nextIdentity, nextBefore);

      final checkpointed = index.checkpointLive(
        path: _opusPath(dir),
        bytes: 320,
        sourceBytes: 320,
        modifiedUs: 33,
        changedUs: 44,
        sampleDigest: _digestB,
      );
      expect(checkpointed, isNotNull);
      expect(checkpointed!.identity, first.identity);
      expect(checkpointed.sourceVersion, 1,
          reason: 'a checkpoint never advances the source version');
      expect(checkpointed.bytes, 320);
      expect(checkpointed.sourceBytes, 320);
      expect(checkpointed.modifiedUs, 33);
      expect(checkpointed.changedUs, 44);
      expect(checkpointed.sampleDigest, _digestB);
      expect(checkpointed.origin, ExportOrigin.live);
      expect(checkpointed.liveToken, 88);
      expect(checkpointed.deviceId, 'DEV-A');
      expect(index.recordFor(_opusPath(dir))!.bytes, 320);
    });

    test('advanceSourceVersion increments the version and stores supplied facts',
        () async {
      final dir = await _tempDir('prov_advance_');
      final index = ExportProvenanceIndex(enabled: false);
      final path = _opusPath(dir);
      _record(
        index,
        path,
        identity: 3,
        sourceVersion: 1,
        sourceBytes: 160,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digestA,
        deviceId: 'DEV-A',
        origin: ExportOrigin.ble,
      );

      final withFacts = index.advanceSourceVersion(
        path: path,
        sourceBytes: 320,
        modifiedUs: 333,
        changedUs: 444,
        sampleDigest: _digestB,
      );
      expect(withFacts, isNotNull);
      final bumped = withFacts!;
      expect(bumped.identity, 3);
      expect(bumped.sourceVersion, 2);
      expect(bumped.sourceBytes, 320);
      expect(bumped.bytes, 320);
      expect(bumped.modifiedUs, 333);
      expect(bumped.changedUs, 444);
      expect(bumped.sampleDigest, _digestB);
      expect(bumped.origin, ExportOrigin.ble);
      expect(bumped.deviceId, 'DEV-A');

      final withoutFacts =
          index.advanceSourceVersion(path: path, sourceBytes: 480);
      expect(withoutFacts, isNotNull);
      final uncheckpointed = withoutFacts!;
      expect(uncheckpointed.identity, 3);
      expect(uncheckpointed.sourceVersion, 3);
      expect(uncheckpointed.sourceBytes, 480);
      expect(uncheckpointed.bytes, 480);
      expect(uncheckpointed.modifiedUs, 0);
      expect(uncheckpointed.changedUs, 0);
      expect(uncheckpointed.sampleDigest, '');

      final partialFacts = index.advanceSourceVersion(
        path: path,
        sourceBytes: 640,
        modifiedUs: 5,
        changedUs: 6,
      );
      expect(partialFacts, isNotNull);
      final partial = partialFacts!;
      expect(partial.sourceVersion, 4);
      expect(partial.sourceBytes, 640);
      expect(partial.bytes, 640);
      expect(partial.modifiedUs, 0,
          reason: 'facts are only stored when all three are supplied');
      expect(partial.changedUs, 0);
      expect(partial.sampleDigest, '');
      expect(index.recordFor(path)!.sourceVersion, 4);
    });

    test('advanceSourceVersion returns null and mutates nothing without a record',
        () async {
      final dir = await _tempDir('prov_advance_absent_');
      final index = ExportProvenanceIndex(enabled: false);
      final other = _opusPath(dir, _fileId + 1);
      final existing = _record(index, other, identity: 4, deviceId: 'DEV-A');
      final nextBefore = index.nextIdentity;

      final absent = index.advanceSourceVersion(
        path: _opusPath(dir),
        sourceBytes: 320,
        modifiedUs: 10,
        changedUs: 20,
        sampleDigest: _digestB,
      );

      expect(absent, isNull,
          reason: 'no record at the path means nothing to advance');
      expect(index.recordFor(_opusPath(dir)), isNull);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(index.nextIdentity, nextBefore);
      final untouched = index.recordFor(other)!;
      expect(untouched.identity, existing.identity);
      expect(untouched.sourceVersion, existing.sourceVersion);
      expect(untouched.sourceBytes, existing.sourceBytes);
      expect(untouched.bytes, existing.bytes);
      expect(untouched.modifiedUs, existing.modifiedUs);
      expect(untouched.changedUs, existing.changedUs);
      expect(untouched.sampleDigest, existing.sampleDigest);
      expect(index.recordsForFileId(_fileId + 1), hasLength(1));
    });

    test(
        'adoptResumedTake turns a legacy, BLE or Wi-Fi record into the live take '
        'without changing its identity, version or file stats', () async {
      final dir = await _tempDir('prov_adopt_resumed_');
      final index = ExportProvenanceIndex(enabled: false);
      final path = _opusPath(dir);

      // Each variant re-seeds the shared path inside the loop: seeding all
      // three eagerly would leave only the last record at that path.
      final cases = <({String label, ExportProvenanceRecord Function() seed})>[
        (
          label: 'legacy',
          seed: () => index.adoptLegacy(
            path: path,
            fileId: _fileId,
            role: ExportFileRole.opus,
            deviceId: 'DEV-OLD',
            bytes: 480,
            modifiedUs: 111,
            changedUs: 222,
            sampleDigest: _digestA,
          ),
        ),
        (
          label: 'ble',
          seed: () => _record(
            index,
            path,
            identity: 6,
            sourceVersion: 2,
            sourceBytes: 480,
            bytes: 480,
            modifiedUs: 111,
            changedUs: 222,
            sampleDigest: _digestA,
            deviceId: 'DEV-OLD',
            origin: ExportOrigin.ble,
          ),
        ),
        (
          label: 'wifi',
          seed: () => _record(
            index,
            path,
            identity: 9,
            sourceVersion: 3,
            sourceBytes: 640,
            bytes: 640,
            modifiedUs: 333,
            changedUs: 444,
            sampleDigest: _digestB,
            deviceId: 'DEV-OLD',
            origin: ExportOrigin.wifi,
          ),
        ),
      ];

      for (final entry in cases) {
        final initial = entry.seed();
        final nextBefore = index.nextIdentity;

        final adopted = index.adoptResumedTake(
          path: '${dir.path}/./$_fileId.opus',
          liveToken: 9901,
          deviceId: 'DEV-NEW',
        );

        expect(adopted, isNotNull, reason: entry.label);
        final rec = adopted!;
        expect(rec.path, _norm(path), reason: entry.label);
        expect(rec.fileId, _fileId, reason: entry.label);
        expect(rec.role, ExportFileRole.opus, reason: entry.label);
        expect(rec.origin, ExportOrigin.live, reason: entry.label);
        expect(rec.liveToken, 9901, reason: entry.label);
        expect(rec.deviceId, 'DEV-NEW', reason: entry.label);
        expect(rec.identity, initial.identity, reason: entry.label);
        expect(rec.sourceVersion, initial.sourceVersion, reason: entry.label);
        expect(rec.sourceBytes, initial.sourceBytes, reason: entry.label);
        expect(rec.bytes, initial.bytes, reason: entry.label);
        expect(rec.modifiedUs, initial.modifiedUs, reason: entry.label);
        expect(rec.changedUs, initial.changedUs, reason: entry.label);
        expect(rec.sampleDigest, initial.sampleDigest, reason: entry.label);
        expect(index.nextIdentity, nextBefore,
            reason: '${entry.label}: adopting never mints an identity');
        final stored = index.recordFor(path)!;
        expect(stored.origin, ExportOrigin.live, reason: entry.label);
        expect(stored.liveToken, 9901, reason: entry.label);
        expect(stored.deviceId, 'DEV-NEW', reason: entry.label);
        expect(stored.identity, initial.identity, reason: entry.label);
        expect(index.recordsForFileId(_fileId), hasLength(1),
            reason: entry.label);
        index.forget(path);
      }
    });

    test(
        'adoptResumedTake fills a null device, clears the device when none is '
        'given and keeps an uncheckpointed record uncheckpointed', () async {
      final dir = await _tempDir('prov_adopt_resumed_edge_');
      final index = ExportProvenanceIndex(enabled: false);
      final nullDevicePath = _opusPath(dir, _fileId);
      _record(
        index,
        nullDevicePath,
        identity: 8,
        sourceVersion: 2,
        sourceBytes: 320,
        bytes: 320,
        modifiedUs: 0,
        changedUs: 0,
        sampleDigest: '',
        deviceId: null,
        origin: ExportOrigin.wifi,
      );

      final adoptedNull = index.adoptResumedTake(
        path: nullDevicePath,
        liveToken: 77,
        deviceId: 'DEV-A',
      );
      expect(adoptedNull, isNotNull);
      expect(adoptedNull!.origin, ExportOrigin.live);
      expect(adoptedNull.liveToken, 77);
      expect(adoptedNull.deviceId, 'DEV-A',
          reason: 'a record downloaded without a device gets the take device');
      expect(adoptedNull.identity, 8);
      expect(adoptedNull.sourceVersion, 2);
      expect(adoptedNull.bytes, 320);
      expect(adoptedNull.sourceBytes, 320);
      expect(adoptedNull.modifiedUs, 0,
          reason: 'adopting keeps an uncheckpointed record uncheckpointed');
      expect(adoptedNull.changedUs, 0);
      expect(adoptedNull.sampleDigest, '');

      final droppedDevice = index.adoptResumedTake(
        path: nullDevicePath,
        liveToken: 78,
        deviceId: null,
      );
      expect(droppedDevice, isNotNull);
      expect(droppedDevice!.origin, ExportOrigin.live);
      expect(droppedDevice.liveToken, 78);
      expect(droppedDevice.deviceId, isNull,
          reason: 'the take device replaces the recorded device');
      expect(droppedDevice.identity, 8);
      expect(droppedDevice.sourceVersion, 2);

      final uncheckpointedPath = _opusPath(dir, _fileId + 1);
      _record(
        index,
        uncheckpointedPath,
        identity: 9,
        sourceVersion: 2,
        sourceBytes: 480,
        bytes: 480,
        modifiedUs: 0,
        changedUs: 0,
        sampleDigest: '',
        deviceId: 'DEV-A',
        origin: ExportOrigin.ble,
      );
      final adoptedUncheckpointed = index.adoptResumedTake(
        path: uncheckpointedPath,
        liveToken: 88,
        deviceId: 'DEV-A',
      );
      expect(adoptedUncheckpointed, isNotNull);
      expect(adoptedUncheckpointed!.origin, ExportOrigin.live);
      expect(adoptedUncheckpointed.liveToken, 88);
      expect(adoptedUncheckpointed.deviceId, 'DEV-A');
      expect(adoptedUncheckpointed.identity, 9);
      expect(adoptedUncheckpointed.sourceVersion, 2);
      expect(adoptedUncheckpointed.sourceBytes, 480);
      expect(adoptedUncheckpointed.bytes, 480);
      expect(adoptedUncheckpointed.modifiedUs, 0);
      expect(adoptedUncheckpointed.changedUs, 0);
      expect(adoptedUncheckpointed.sampleDigest, '');
    });

    test('adoptResumedTake returns null and mutates nothing without a record',
        () async {
      final dir = await _tempDir('prov_adopt_resumed_absent_');
      final index = ExportProvenanceIndex(enabled: false);
      final other = _opusPath(dir, _fileId + 1);
      final existing = _record(index, other, identity: 4, deviceId: 'DEV-A');
      final nextBefore = index.nextIdentity;

      final absent = index.adoptResumedTake(
        path: _opusPath(dir),
        liveToken: 55,
        deviceId: 'DEV-A',
      );

      expect(absent, isNull);
      expect(index.recordFor(_opusPath(dir)), isNull);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(index.nextIdentity, nextBefore);
      final untouched = index.recordFor(other)!;
      expect(untouched.origin, existing.origin);
      expect(untouched.liveToken, existing.liveToken);
      expect(untouched.deviceId, existing.deviceId);
      expect(untouched.identity, existing.identity);
      expect(untouched.sourceVersion, existing.sourceVersion);
      expect(index.recordsForFileId(_fileId + 1), hasLength(1));
    });

    test('renamePath moves the record under the normalized destination',
        () async {
      final dir = await _tempDir('prov_rename_');
      final index = ExportProvenanceIndex(enabled: false);
      final source = _opusPath(dir);
      final target = p.join(dir.path, '${_fileId}_old.opus');
      final rawTarget = '${dir.path}/./${_fileId}_old.opus';
      _record(
        index,
        source,
        identity: 5,
        sourceVersion: 2,
        bytes: 320,
        modifiedUs: 12,
        changedUs: 34,
        sampleDigest: _digestA,
        origin: ExportOrigin.wifi,
        deviceId: 'DEV-A',
      );

      index.renamePath(source, rawTarget);

      expect(index.recordFor(source), isNull);
      final moved = index.recordFor(rawTarget);
      expect(moved, isNotNull);
      expect(moved!.path, _norm(target));
      expect(moved.fileId, _fileId);
      expect(moved.identity, 5);
      expect(moved.sourceVersion, 2);
      expect(moved.sourceBytes, 320);
      expect(moved.bytes, 320);
      expect(moved.deviceId, 'DEV-A');
      expect(moved.origin, ExportOrigin.wifi);
      expect(moved.modifiedUs, 12);
      expect(moved.changedUs, 34);
      expect(moved.sampleDigest, _digestA);
      expect(index.recordsForFileId(_fileId), hasLength(1));
    });

    test('knownDeviceIds follows records, renames and forgets', () async {
      final dir = await _tempDir('prov_devices_');
      final index = ExportProvenanceIndex(enabled: false);
      _record(index, _opusPath(dir, _fileId), deviceId: 'DEV-A');
      _record(index, _opusPath(dir, _fileId + 1), deviceId: 'DEV-B');
      _record(index, _opusPath(dir, _fileId + 2), deviceId: null);
      index.adoptLegacy(
        path: _wavPath(dir, _fileId + 3),
        fileId: _fileId + 3,
        role: ExportFileRole.wav,
        deviceId: 'DEV-C',
        bytes: 64,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digestB,
      );
      expect(index.knownDeviceIds, {'DEV-A', 'DEV-B', 'DEV-C'});

      final renamed = p.join(dir.path, '${_fileId + 1}_label.opus');
      index.renamePath(_opusPath(dir, _fileId + 1), renamed);
      expect(index.knownDeviceIds, contains('DEV-B'));

      index.forget(_opusPath(dir, _fileId));
      expect(index.knownDeviceIds, {'DEV-B', 'DEV-C'},
          reason: 'forgetting the only record of a device drops its id');
      index.forget(renamed);
      expect(index.knownDeviceIds, {'DEV-C'});
      expect(index.recordFor(renamed), isNull);
      expect(index.recordsForFileId(_fileId + 1), isEmpty);
    });

    test('forgetMissingForFileId forgets only missing files of that id',
        () async {
      final dir = await _tempDir('prov_missing_');
      final index = ExportProvenanceIndex(enabled: false);
      final opus = File(_opusPath(dir))
        ..writeAsBytesSync(List<int>.filled(160, 1));
      final wav = File(_wavPath(dir))
        ..writeAsBytesSync(List<int>.filled(320, 2));
      final other = File(_opusPath(dir, _fileId + 1))
        ..writeAsBytesSync(List<int>.filled(160, 3));
      final missingPath = p.join(dir.path, '${_fileId}_old.opus');
      _record(index, opus.path, identity: 1);
      _record(
        index,
        wav.path,
        identity: 1,
        role: ExportFileRole.wav,
        bytes: 320,
        sourceBytes: 160,
      );
      _record(index, other.path, identity: 2);
      _record(index, missingPath, identity: 3);

      expect(index.forgetMissingForFileId(_fileId), 1);
      expect(index.recordFor(missingPath), isNull);
      expect(index.recordFor(opus.path), isNotNull);
      expect(index.recordFor(wav.path), isNotNull);
      expect(index.recordFor(other.path), isNotNull);
      expect(index.recordsForFileId(_fileId), hasLength(2));

      wav.deleteSync();
      expect(index.forgetMissingForFileId(_fileId), 1);
      expect(index.recordFor(wav.path), isNull);
      expect(index.recordFor(opus.path), isNotNull);
      expect(index.recordFor(other.path), isNotNull);
      expect(index.forgetMissingForFileId(_fileId), 0);
    });

    test('pruneMissing forgets records outside the surviving path set',
        () async {
      final dir = await _tempDir('prov_prune_');
      final index = ExportProvenanceIndex(enabled: false);
      final first = _opusPath(dir, _fileId);
      final second = _opusPath(dir, _fileId + 1);
      final third = _wavPath(dir, _fileId + 2);
      _record(index, first, deviceId: 'DEV-A');
      _record(index, second, deviceId: 'DEV-B');
      _record(
        index,
        third,
        deviceId: 'DEV-C',
        role: ExportFileRole.wav,
        bytes: 320,
      );

      expect(index.pruneMissing({_norm(first), _norm(third)}), 1);
      expect(index.recordFor(second), isNull);
      expect(index.recordFor(first), isNotNull);
      expect(index.recordFor(third), isNotNull);

      expect(index.pruneMissing(<String>{}), 2);
      expect(index.recordFor(first), isNull);
      expect(index.recordFor(third), isNull);
      expect(index.recordsForFileId(_fileId), isEmpty);
    });
  });

  group('enabled index persistence', () {
    test('is unloaded until load and a missing file is a clean first run',
        () async {
      final dir = await _tempDir('prov_firstrun_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = ExportProvenanceIndex(enabled: true, debugFile: file);
      expect(index.enabled, isTrue);
      expect(index.isLoaded, isFalse);
      expect(index.loadFailed, isFalse);

      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(_opusPath(dir)), isNull);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(file.existsSync(), isFalse,
          reason: 'a first-run load must not create the file');
      expect(File('${file.path}.bak').existsSync(), isFalse);
      await index.close();
    });

    test('round-trips every record field and the identity counter through JSON',
        () async {
      final dir = await _tempDir('prov_roundtrip_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final target = File(_opusPath(dir))
        ..writeAsBytesSync(
          List<int>.generate(320, (i) => (i * 11 + 5) & 0xff),
        );
      final fp = LocalFileFingerprint.capture(target.path, expectedLength: 320)!;
      final index = await _enabledIndex(file);
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(ExportProvenanceIndex.schemaVersion, 1);

      final identity = index.allocateIdentity();
      expect(identity, greaterThanOrEqualTo(1));
      expect(index.nextIdentity, greaterThanOrEqualTo(identity));
      final record = index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: identity,
        sourceVersion: 2,
        sourceBytes: 320,
        deviceId: 'DEV-A',
        bytes: 320,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: _digestA,
        liveToken: 55,
      );
      expect(record.liveToken, 55);

      final wavTarget = _wavPath(dir);
      index.recordVerified(
        path: wavTarget,
        role: ExportFileRole.wav,
        origin: ExportOrigin.ble,
        identity: identity,
        sourceVersion: 2,
        sourceBytes: 320,
        deviceId: null,
        bytes: 640,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digestB,
      );
      await index.flush();

      final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(doc['version'], ExportProvenanceIndex.schemaVersion);
      expect(doc.containsKey('updatedAt'), isTrue);
      expect(doc['nextIdentity'], isA<int>());
      final records = _recs(doc);
      expect(records, hasLength(2));
      final opusJson = records.firstWhere(
        (r) => r['fileId'] == _fileId && r['role'] == 'opus',
      );
      expect(opusJson['path'], _norm(target.path));
      expect(opusJson['role'], 'opus');
      expect(opusJson['origin'], 'wifi');
      expect(opusJson['identity'], identity);
      expect(opusJson['sourceVersion'], 2);
      expect(opusJson['sourceBytes'], 320);
      expect(opusJson['deviceId'], 'DEV-A');
      expect(opusJson['bytes'], 320);
      expect(opusJson['modifiedUs'], fp.modifiedUs);
      expect(opusJson['changedUs'], fp.changedUs);
      expect(opusJson['sampleDigest'], _digestA);
      expect(opusJson['liveToken'], 55);
      final wavJson = records.firstWhere(
        (r) => r['path'] == _norm(wavTarget),
      );
      expect(wavJson['role'], 'wav');
      expect(wavJson['origin'], 'ble');
      expect(wavJson['deviceId'], isNull);
      await index.close();

      final reloaded = await _enabledIndex(file);
      expect(reloaded.loadFailed, isFalse);
      expect(reloaded.isLoaded, isTrue);
      final again = reloaded.recordFor(target.path);
      expect(again, isNotNull);
      expect(again!.path, _norm(target.path));
      expect(again.fileId, _fileId);
      expect(again.role, ExportFileRole.opus);
      expect(again.origin, ExportOrigin.wifi);
      expect(again.identity, identity);
      expect(again.sourceVersion, 2);
      expect(again.sourceBytes, 320);
      expect(again.deviceId, 'DEV-A');
      expect(again.bytes, 320);
      expect(again.modifiedUs, fp.modifiedUs);
      expect(again.changedUs, fp.changedUs);
      expect(again.sampleDigest, _digestA);
      expect(again.liveToken, 55);
      final wavAgain = reloaded.recordFor(wavTarget);
      expect(wavAgain, isNotNull);
      expect(wavAgain!.role, ExportFileRole.wav);
      expect(wavAgain.origin, ExportOrigin.ble);
      expect(wavAgain.deviceId, isNull);
      expect(wavAgain.liveToken, isNull);
      expect(reloaded.knownDeviceIds, {'DEV-A'});
      final nextIdentity = reloaded.allocateIdentity();
      expect(nextIdentity, greaterThan(identity));
      expect(reloaded.nextIdentity, greaterThanOrEqualTo(nextIdentity));
      await reloaded.close();
    });

    test('advances the source version across a reload with and without facts',
        () async {
      final dir = await _tempDir('prov_version_reload_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final opus = File(_opusPath(dir))
        ..writeAsBytesSync(List<int>.generate(320, (i) => (i + 1) & 0xff));
      final fp = LocalFileFingerprint.capture(opus.path, expectedLength: 320)!;
      final index = await _enabledIndex(file);
      final identity = index.allocateIdentity();
      index.recordVerified(
        path: opus.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.live,
        identity: identity,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: 'DEV-A',
        bytes: 160,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: _digestA,
        liveToken: 7,
      );
      index.advanceSourceVersion(
        path: opus.path,
        sourceBytes: 320,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      await index.flush();
      await index.close();

      final firstReload = await _enabledIndex(file);
      expect(firstReload.loadFailed, isFalse);
      final v2 = firstReload.recordFor(opus.path)!;
      expect(v2.identity, identity);
      expect(v2.sourceVersion, 2);
      expect(v2.sourceBytes, 320);
      expect(v2.bytes, 320);
      expect(v2.modifiedUs, fp.modifiedUs);
      expect(v2.changedUs, fp.changedUs);
      expect(v2.sampleDigest, fp.sampleDigest);
      expect(v2.liveToken, 7);

      firstReload.advanceSourceVersion(path: opus.path, sourceBytes: 480);
      await firstReload.flush();
      await firstReload.close();

      final secondReload = await _enabledIndex(file);
      expect(secondReload.loadFailed, isFalse);
      final v3 = secondReload.recordFor(opus.path)!;
      expect(v3.identity, identity);
      expect(v3.sourceVersion, 3);
      expect(v3.sourceBytes, 480);
      expect(v3.bytes, 480);
      expect(v3.modifiedUs, 0,
          reason: 'a version bump without disk facts is uncheckpointed');
      expect(v3.changedUs, 0);
      expect(v3.sampleDigest, '');
      await secondReload.close();
    });

    test(
        'allocates identities above both the stored counter and the largest recorded identity',
        () async {
      final dir = await _tempDir('prov_identity_');
      final base = await _savedDocument(dir);

      // A stored counter behind the largest recorded identity must not cause
      // an identity to be reused.
      final behind = _copy(base);
      behind['nextIdentity'] = 1;
      _recs(behind)[0]['identity'] = 500;
      final behindFile = File(p.join(dir.path, 'behind.json'));
      behindFile.writeAsStringSync(jsonEncode(behind));
      final behindIndex = await _enabledIndex(behindFile);
      expect(behindIndex.loadFailed, isFalse);
      final fromBehind = behindIndex.allocateIdentity();
      expect(fromBehind, greaterThanOrEqualTo(501));
      final second = behindIndex.allocateIdentity();
      expect(second, greaterThan(fromBehind));
      await behindIndex.close();

      // A stored counter ahead of every record wins over the record scan.
      final ahead = _copy(base);
      ahead['nextIdentity'] = 900;
      _recs(ahead)[0]['identity'] = 500;
      final aheadFile = File(p.join(dir.path, 'ahead.json'));
      aheadFile.writeAsStringSync(jsonEncode(ahead));
      final aheadIndex = await _enabledIndex(aheadFile);
      expect(aheadIndex.loadFailed, isFalse);
      expect(aheadIndex.allocateIdentity(), greaterThanOrEqualTo(900));
      await aheadIndex.close();
    });

    test('flush persists pending mutations and close persists what is queued',
        () async {
      final dir = await _tempDir('prov_flush_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = await _enabledIndex(file);
      _record(index, _opusPath(dir), identity: 1);
      await index.flush();
      var doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(doc), hasLength(1));

      index.recordDerivative(
        path: _wavPath(dir),
        origin: ExportOrigin.wifi,
        identity: 1,
        sourceVersion: 1,
        sourceBytes: 320,
        deviceId: 'DEV-A',
        bytes: 640,
        modifiedUs: 5,
        changedUs: 6,
        sampleDigest: _digestB,
      );
      await index.close();
      doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(doc), hasLength(2));
    });

    test('debugFileOverride supplies the file when none is injected', () async {
      final dir = await _tempDir('prov_override_');
      final override = File(p.join(dir.path, 'export_provenance.json'));
      ExportProvenanceIndex.debugFileOverride = override;
      addTearDown(() {
        ExportProvenanceIndex.debugFileOverride = null;
      });
      final index = ExportProvenanceIndex(enabled: true);
      await index.load();
      _record(index, _opusPath(dir), identity: 1);
      await index.flush();
      await index.close();
      expect(override.existsSync(), isTrue);
      final doc = jsonDecode(override.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(doc), hasLength(1));
    });

    test('debugDrainPendingWrites flushes a registered enabled index', () async {
      final dir = await _tempDir('prov_drain_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = await _enabledIndex(file);
      _record(index, _opusPath(dir), identity: 1);
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(file.existsSync(), isTrue);
      final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(doc), hasLength(1));
      await index.close();
    });

    test('absent-path no-ops schedule no write for adoptResumedTake or advanceSourceVersion',
        () async {
      final dir = await _tempDir('prov_absent_nowrite_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = await _enabledIndex(file);
      final existingPath = _opusPath(dir, _fileId + 1);
      _record(index, existingPath, identity: 1);
      await index.flush();
      final before = file.readAsBytesSync();
      final nextBefore = index.nextIdentity;
      final absentPath = _opusPath(dir);

      expect(
        index.adoptResumedTake(
          path: absentPath,
          liveToken: 3,
          deviceId: 'DEV-A',
        ),
        isNull,
      );
      expect(
        index.advanceSourceVersion(path: absentPath, sourceBytes: 320),
        isNull,
      );
      await ExportProvenanceIndex.debugDrainPendingWrites();

      expect(index.nextIdentity, nextBefore);
      expect(index.recordFor(absentPath), isNull);
      expect(index.recordFor(existingPath), isNotNull);
      expect(file.readAsBytesSync(), before,
          reason: 'an absent-path no-op must not schedule a write');
      expect(File('${file.path}.bak').existsSync(), isFalse);
      expect(File('${file.path}.tmp').existsSync(), isFalse);
      await index.close();
    });

    test('write failure leaves the in-memory index usable and a later write persists',
        () async {
      final dir = await _tempDir('prov_writefail_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = await _enabledIndex(file);
      final blocker = Directory(file.path)..createSync(recursive: true);

      _record(index, _opusPath(dir), identity: 1);
      await index.flush();
      expect(index.recordFor(_opusPath(dir)), isNotNull,
          reason: 'a failed write must not drop the in-memory record');
      final minted = index.allocateIdentity();
      expect(minted, greaterThanOrEqualTo(1));

      index.recordDerivative(
        path: _wavPath(dir),
        origin: ExportOrigin.ble,
        identity: 1,
        sourceVersion: 1,
        sourceBytes: 320,
        deviceId: 'DEV-A',
        bytes: 640,
        modifiedUs: 5,
        changedUs: 6,
        sampleDigest: _digestB,
      );
      expect(index.recordFor(_wavPath(dir)), isNotNull);
      expect(index.recordsForFileId(_fileId), hasLength(2));

      blocker.deleteSync(recursive: true);
      final thirdPath = _opusPath(dir, _fileId + 1);
      _record(index, thirdPath, identity: 2);
      await index.flush();
      expect(file.existsSync(), isTrue);
      final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(doc), hasLength(3));
      await index.close();
    });
  });

  group('load validation and recovery', () {
    test(
        'reports loadFailed and an empty index for corrupt or non-object files '
        'and preserves each as a corrupt copy', () async {
      for (final raw in <String>['{not json', '[]', '"text"', '']) {
        final dir = await _tempDir('prov_corrupt_');
        final file = File(p.join(dir.path, 'export_provenance.json'));
        file.writeAsStringSync(raw);
        final before = file.readAsBytesSync();
        final index = ExportProvenanceIndex(enabled: true, debugFile: file);
        await index.load();
        expect(index.isLoaded, isTrue, reason: 'raw="$raw"');
        expect(index.loadFailed, isTrue, reason: 'raw="$raw"');
        expect(index.recordsForFileId(_fileId), isEmpty, reason: 'raw="$raw"');
        expect(index.recordFor(_opusPath(dir)), isNull, reason: 'raw="$raw"');
        final corrupt = File('${file.path}.corrupt');
        expect(file.existsSync(), isFalse,
            reason:
                'raw="$raw": a readable, definitely invalid file is moved aside '
                'before load returns');
        expect(corrupt.existsSync(), isTrue, reason: 'raw="$raw"');
        expect(corrupt.readAsBytesSync(), before,
            reason: 'raw="$raw": self-heal preserves every byte');
        expect(File('${file.path}.bak').existsSync(), isFalse,
            reason: 'raw="$raw"');
        expect(File('${file.path}.bak.corrupt').existsSync(), isFalse,
            reason: 'raw="$raw"');
        expect(File('${file.path}.tmp').existsSync(), isFalse,
            reason: 'raw="$raw"');
        await index.flush();
        expect(file.existsSync(), isFalse,
            reason:
                'raw="$raw": a rejected write must not recreate the damaged '
                'file');
        expect(corrupt.readAsBytesSync(), before,
            reason:
                'raw="$raw": a rejected write must not modify the preserved '
                'bytes');
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)).toList(),
          ['export_provenance.json.corrupt'],
          reason: 'raw="$raw": nothing else may be written',
        );
        await index.close();
        expect(file.existsSync(), isFalse,
            reason: 'raw="$raw": close never moves or recreates anything');
        expect(corrupt.readAsBytesSync(), before,
            reason: 'raw="$raw": self-heal preserves every byte');
        expect(File('${file.path}.bak').existsSync(), isFalse,
            reason: 'raw="$raw"');
        expect(File('${file.path}.tmp').existsSync(), isFalse,
            reason: 'raw="$raw"');
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)).toList(),
          ['export_provenance.json.corrupt'],
          reason: 'raw="$raw": close writes nothing',
        );
      }
    });

    test(
        'fails closed when neither the main file nor its backup can be read '
        'and leaves both untouched', () async {
      final dir = await _tempDir('prov_corrupt_both_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final bak = File('${main.path}.bak');
      main.writeAsStringSync('{broken main');
      bak.writeAsStringSync('{broken backup');
      final mainBefore = main.readAsBytesSync();
      final bakBefore = bak.readAsBytesSync();
      // Unreadable candidates are the carve-out of the self-heal: a file that
      // cannot be read might become readable later and must not be moved.
      _chmod('000', main.path);
      _chmod('000', bak.path);
      addTearDown(() {
        for (final file in <File>[main, bak]) {
          try {
            if (file.existsSync()) _chmod('600', file.path);
          } catch (_) {}
        }
      });

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isTrue);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(main.existsSync(), isTrue,
          reason: 'an unreadable candidate is left at its path by load');
      expect(bak.existsSync(), isTrue);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      try {
        _record(index, _opusPath(dir), identity: 1);
      } catch (_) {
        // Rejecting the mutation outright is also fail-closed.
      }
      await index.flush();
      _chmod('600', main.path);
      _chmod('600', bak.path);
      expect(main.readAsBytesSync(), mainBefore,
          reason:
              'a failed load and a rejected write leave the unreadable main '
              'untouched');
      expect(bak.readAsBytesSync(), bakBefore);
      expect(main.existsSync(), isTrue);
      expect(bak.existsSync(), isTrue);
      expect(File('${main.path}.corrupt').existsSync(), isFalse,
          reason: 'an unreadable candidate is never moved aside');
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      await index.close();
      expect(main.existsSync(), isTrue);
      expect(bak.existsSync(), isTrue);
      expect(main.readAsBytesSync(), mainBefore);
      expect(bak.readAsBytesSync(), bakBefore);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList()
          ..sort(),
        ['export_provenance.json', 'export_provenance.json.bak'],
      );
    });

    test('recovers from a valid backup when the main file is damaged', () async {
      final dir = await _tempDir('prov_bak_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final doc = await _savedDocument(dir);
      final recordPath = _recs(doc)[0]['path'] as String;
      final bak = File('${main.path}.bak');
      bak.writeAsStringSync(jsonEncode(doc));
      main.writeAsStringSync('{damaged main');

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(recordPath), isNotNull);
      await index.close();
    });

    test('skips a main file with an unknown version in favour of a valid backup',
        () async {
      final dir = await _tempDir('prov_bak_version_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final doc = await _savedDocument(dir);
      final recordPath = _recs(doc)[0]['path'] as String;
      final bak = File('${main.path}.bak');
      bak.writeAsStringSync(jsonEncode(doc));
      final newer = _copy(doc);
      newer['version'] = 2;
      main.writeAsStringSync(jsonEncode(newer));

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(recordPath), isNotNull);
      await index.close();
    });

    test('refreshes the backup from the new main after a backup recovery',
        () async {
      final dir = await _tempDir('prov_bak_refresh_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final doc = await _savedDocument(dir);
      final recordPath = _recs(doc)[0]['path'] as String;
      final bak = File('${main.path}.bak');
      bak.writeAsStringSync(jsonEncode(doc));
      main.writeAsStringSync('{damaged main');

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.loadFailed, isFalse);
      final newPath = _wavPath(dir);
      index.recordDerivative(
        path: newPath,
        origin: ExportOrigin.wifi,
        identity: 2,
        sourceVersion: 1,
        sourceBytes: 320,
        deviceId: 'DEV-A',
        bytes: 640,
        modifiedUs: 5,
        changedUs: 6,
        sampleDigest: _digestB,
      );
      await index.flush();

      final mainDoc = jsonDecode(main.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(mainDoc).any((r) => r['path'] == _norm(newPath)), isTrue);
      expect(_recs(mainDoc).any((r) => r['path'] == _norm(recordPath)), isTrue);
      final bakDoc = jsonDecode(bak.readAsStringSync()) as Map<String, dynamic>;
      expect(_recs(bakDoc).any((r) => r['path'] == _norm(newPath)), isTrue,
          reason:
              'the first write after a backup recovery refreshes the backup from the new main');
      expect(_recs(bakDoc).any((r) => r['path'] == _norm(recordPath)), isTrue);
      await index.close();
    });

    test('prefers a valid main file over a valid backup', () async {
      final dir = await _tempDir('prov_main_wins_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final doc = await _savedDocument(dir);
      final mainPath = _recs(doc)[0]['path'] as String;
      final bakDoc = _copy(doc);
      final bakRec = _recs(bakDoc)[0];
      bakRec['path'] = p.join(dir.path, '1700000999.opus');
      bakRec['fileId'] = 1700000999;
      final bak = File('${main.path}.bak');
      bak.writeAsStringSync(jsonEncode(bakDoc));

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(mainPath), isNotNull);
      expect(index.recordFor(p.join(dir.path, '1700000999.opus')), isNull);
      await index.close();
    });

    test('rejects every invalid record shape and preserves each as a corrupt copy',
        () async {
      final shape = await _tempDir('prov_shape_');
      final base = await _savedDocument(shape);
      // An integer `version` other than 1 is not corrupt: it was written by
      // another build and stays untouched at its path (see the dedicated
      // self-heal test below), so it is not part of this invalid-shape loop.
      final invalidCases = <String, void Function(Map<String, dynamic>)>{
        'string schema version': (doc) {
          doc['version'] = '1';
        },
        'missing schema version': (doc) {
          doc.remove('version');
        },
        'records not a list': (doc) {
          doc['records'] = <String, Object?>{};
        },
        'record not an object': (doc) {
          doc['records'] = <Object?>[42];
        },
        'non-string path': (doc) {
          _recs(doc)[0]['path'] = 42;
        },
        'missing path': (doc) {
          _recs(doc)[0].remove('path');
        },
        'string byte count': (doc) {
          _recs(doc)[0]['bytes'] = '320';
        },
        'string file id': (doc) {
          _recs(doc)[0]['fileId'] = '$_fileId';
        },
        'non-string device id': (doc) {
          _recs(doc)[0]['deviceId'] = 7;
        },
        'negative identity': (doc) {
          _recs(doc)[0]['identity'] = -1;
        },
        'zero source version': (doc) {
          _recs(doc)[0]['sourceVersion'] = 0;
        },
        'zero source bytes': (doc) {
          _recs(doc)[0]['sourceBytes'] = 0;
        },
        'zero bytes': (doc) {
          _recs(doc)[0]['bytes'] = 0;
        },
        'unknown role': (doc) {
          _recs(doc)[0]['role'] = 'video';
        },
        'unknown origin': (doc) {
          _recs(doc)[0]['origin'] = 'cloud';
        },
        'duplicate path': (doc) {
          _recs(doc).add(_copy(_recs(doc)[0]));
        },
        'duplicate normalized path': (doc) {
          final copy = _copy(_recs(doc)[0]);
          final original = _recs(doc)[0]['path'] as String;
          copy['path'] = '${p.dirname(original)}/./${p.basename(original)}';
          _recs(doc).add(copy);
        },
        'string identity counter': (doc) {
          doc['nextIdentity'] = 'one';
        },
        'missing identity counter': (doc) {
          doc.remove('nextIdentity');
        },
        'negative identity counter': (doc) {
          doc['nextIdentity'] = -3;
        },
        'short digest': (doc) {
          _recs(doc)[0]['sampleDigest'] = '0123456789abcdef';
        },
        'uppercase digest': (doc) {
          _recs(doc)[0]['sampleDigest'] = '0123456789ABCDEF0123456789ABCDEF';
        },
        'non-hex digest': (doc) {
          _recs(doc)[0]['sampleDigest'] = 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz';
        },
        'uncheckpointed record with malformed digest': (doc) {
          _recs(doc)[0]['modifiedUs'] = 0;
          _recs(doc)[0]['changedUs'] = 0;
          _recs(doc)[0]['sampleDigest'] = 'not-a-digest';
        },
        'checkpointed record with empty digest': (doc) {
          _recs(doc)[0]['sampleDigest'] = '';
        },
        'partially checkpointed record with empty digest': (doc) {
          _recs(doc)[0]['modifiedUs'] = 0;
          _recs(doc)[0]['changedUs'] = 77;
          _recs(doc)[0]['sampleDigest'] = '';
        },
      };

      for (final entry in invalidCases.entries) {
        final dir = await _tempDir('prov_invalid_');
        final file = File(p.join(dir.path, 'export_provenance.json'));
        final doc = _copy(base);
        entry.value(doc);
        file.writeAsStringSync(jsonEncode(doc));
        final before = file.readAsBytesSync();

        final index = ExportProvenanceIndex(enabled: true, debugFile: file);
        await index.load();
        expect(index.isLoaded, isTrue, reason: entry.key);
        expect(index.loadFailed, isTrue,
            reason: '${entry.key}: the whole load must fail closed');
        expect(index.recordsForFileId(_fileId), isEmpty,
            reason: '${entry.key}: no record may survive a rejected file');
        expect(index.recordFor(_recs(base)[0]['path'] as String), isNull,
            reason: entry.key);

        try {
          _record(index, _opusPath(dir), identity: 1);
        } catch (_) {
          // Rejecting the mutation outright is also fail-closed.
        }
        final corrupt = File('${file.path}.corrupt');
        expect(file.existsSync(), isFalse,
            reason:
                '${entry.key}: a readable, definitely invalid file is moved aside before load returns');
        expect(corrupt.existsSync(), isTrue, reason: entry.key);
        expect(corrupt.readAsBytesSync(), before,
            reason: '${entry.key}: self-heal preserves every byte');
        expect(File('${file.path}.bak').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${file.path}.bak.corrupt').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${file.path}.tmp').existsSync(), isFalse,
            reason: entry.key);
        await index.flush();
        expect(file.existsSync(), isFalse,
            reason:
                '${entry.key}: a rejected write must not recreate the damaged file');
        expect(corrupt.readAsBytesSync(), before,
            reason:
                '${entry.key}: a rejected write must not modify the preserved bytes');
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)).toList(),
          ['export_provenance.json.corrupt'],
          reason: '${entry.key}: nothing else may be written',
        );
        await index.close();
        expect(file.existsSync(), isFalse,
            reason: '${entry.key}: close never moves or recreates anything');
        expect(corrupt.readAsBytesSync(), before,
            reason: '${entry.key}: self-heal preserves every byte');
        expect(File('${file.path}.bak').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${file.path}.tmp').existsSync(), isFalse,
            reason: entry.key);
      }
    });

    test('accepts an uncheckpointed record with an empty or valid digest',
        () async {
      final dir = await _tempDir('prov_uncheckpointed_');
      final doc = await _savedDocument(dir);
      _recs(doc)[0]['modifiedUs'] = 0;
      _recs(doc)[0]['changedUs'] = 0;
      _recs(doc)[0]['sampleDigest'] = '';
      final recordPath = _recs(doc)[0]['path'] as String;

      final emptyFile = File(p.join(dir.path, 'uncheckpointed_empty.json'));
      emptyFile.writeAsStringSync(jsonEncode(doc));
      final emptyIndex = await _enabledIndex(emptyFile);
      expect(emptyIndex.loadFailed, isFalse);
      final emptyRecord = emptyIndex.recordFor(recordPath);
      expect(emptyRecord, isNotNull);
      expect(emptyRecord!.modifiedUs, 0);
      expect(emptyRecord.changedUs, 0);
      expect(emptyRecord.sampleDigest, '');
      await emptyIndex.close();

      _recs(doc)[0]['sampleDigest'] = _digestA;
      final digestFile = File(p.join(dir.path, 'uncheckpointed_digest.json'));
      digestFile.writeAsStringSync(jsonEncode(doc));
      final digestIndex = await _enabledIndex(digestFile);
      expect(digestIndex.loadFailed, isFalse);
      final digestRecord = digestIndex.recordFor(recordPath);
      expect(digestRecord, isNotNull);
      expect(digestRecord!.modifiedUs, 0);
      expect(digestRecord.changedUs, 0);
      expect(digestRecord.sampleDigest, _digestA);
      await digestIndex.close();
    });
  });

  group('self-heal at the end of a failed load', () {
    test(
        'an invalid main file with no backup is moved to .corrupt before load '
        'returns and nothing is persisted afterwards', () async {
      final dir = await _tempDir('prov_heal_main_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      const damaged = '{not a provenance document';
      main.writeAsStringSync(damaged);
      final original = main.readAsBytesSync();

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isTrue);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(index.recordFor(_opusPath(dir)), isNull);
      final corrupt = File('${main.path}.corrupt');
      expect(main.existsSync(), isFalse,
          reason:
              'self-heal at the end of a failed load moves the damaged file aside '
              'before load returns');
      expect(corrupt.existsSync(), isTrue);
      expect(corrupt.readAsBytesSync(), original,
          reason: 'self-heal preserves every byte and deletes nothing');
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json.corrupt'],
      );

      try {
        _record(index, _opusPath(dir), identity: 1);
      } catch (_) {
        // Rejecting the mutation outright is also fail-closed.
      }
      await index.flush();
      expect(main.existsSync(), isFalse,
          reason: 'a failed load and a rejected write must not create a main file');
      expect(corrupt.readAsBytesSync(), original,
          reason: 'a rejected write must not modify the preserved bytes');
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json.corrupt'],
      );
      await index.close();
      expect(main.existsSync(), isFalse,
          reason: 'close never moves or recreates anything');
      expect(corrupt.readAsBytesSync(), original);
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json.corrupt'],
      );

      final second = ExportProvenanceIndex(enabled: true, debugFile: main);
      await second.load();
      expect(second.isLoaded, isTrue);
      expect(second.loadFailed, isFalse,
          reason: 'after self-heal the next instance loads as a normal first run');
      expect(second.recordsForFileId(_fileId), isEmpty);
      expect(second.recordFor(_opusPath(dir)), isNull);
      expect(main.existsSync(), isFalse,
          reason: 'a clean first run creates nothing during load');
      expect(corrupt.readAsBytesSync(), original);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json.corrupt'],
      );
      await second.close();
      expect(main.existsSync(), isFalse);
      expect(corrupt.readAsBytesSync(), original);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json.corrupt'],
      );
    });

    test(
        'an invalid main file and an invalid backup are both moved to .corrupt '
        'before load returns', () async {
      final dir = await _tempDir('prov_heal_both_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final bak = File('${main.path}.bak');
      main.writeAsStringSync('{broken main');
      bak.writeAsStringSync('{broken backup');
      final mainBytes = main.readAsBytesSync();
      final bakBytes = bak.readAsBytesSync();

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isTrue);
      expect(index.recordsForFileId(_fileId), isEmpty);
      final corruptMain = File('${main.path}.corrupt');
      final corruptBak = File('${main.path}.bak.corrupt');
      expect(main.existsSync(), isFalse);
      expect(bak.existsSync(), isFalse);
      expect(corruptMain.existsSync(), isTrue);
      expect(corruptBak.existsSync(), isTrue);
      expect(corruptMain.readAsBytesSync(), mainBytes);
      expect(corruptBak.readAsBytesSync(), bakBytes);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList()..sort(),
        ['export_provenance.json.bak.corrupt', 'export_provenance.json.corrupt'],
      );
      await index.close();
      expect(corruptMain.readAsBytesSync(), mainBytes);
      expect(corruptBak.readAsBytesSync(), bakBytes);
      expect(main.existsSync(), isFalse);
      expect(bak.existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList()..sort(),
        ['export_provenance.json.bak.corrupt', 'export_provenance.json.corrupt'],
      );
    });

    test(
        'a successful load of a valid main file moves nothing, with no backup, '
        'an invalid backup or a valid backup beside it', () async {
      final shape = await _tempDir('prov_heal_valid_shape_');
      final base = await _savedDocument(shape);
      final recordPath = _recs(base)[0]['path'] as String;
      final variants = <String, List<int>? Function(File)>{
        'no backup': (_) => null,
        'invalid backup': (_) => utf8.encode('{stale broken backup'),
        'valid backup': (main) => File(main.path).readAsBytesSync(),
      };
      for (final entry in variants.entries) {
        final dir = await _tempDir('prov_heal_valid_');
        final main = File(p.join(dir.path, 'export_provenance.json'));
        final bak = File('${main.path}.bak');
        main.writeAsStringSync(jsonEncode(base));
        final mainBefore = main.readAsBytesSync();
        final bakBytes = entry.value(main);
        if (bakBytes != null) bak.writeAsBytesSync(bakBytes);

        final index = ExportProvenanceIndex(enabled: true, debugFile: main);
        await index.load();
        expect(index.isLoaded, isTrue, reason: entry.key);
        expect(index.loadFailed, isFalse, reason: entry.key);
        expect(index.recordFor(recordPath), isNotNull, reason: entry.key);
        expect(main.existsSync(), isTrue, reason: entry.key);
        expect(main.readAsBytesSync(), mainBefore, reason: entry.key);
        if (bakBytes == null) {
          expect(bak.existsSync(), isFalse, reason: entry.key);
        } else {
          expect(bak.existsSync(), isTrue, reason: entry.key);
          expect(bak.readAsBytesSync(), bakBytes, reason: entry.key);
        }
        expect(File('${main.path}.corrupt').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${main.path}.bak.corrupt').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${main.path}.tmp').existsSync(), isFalse,
            reason: entry.key);
        await index.close();
        expect(main.existsSync(), isTrue, reason: entry.key);
        expect(main.readAsBytesSync(), mainBefore, reason: entry.key);
        if (bakBytes == null) {
          expect(bak.existsSync(), isFalse, reason: entry.key);
        } else {
          expect(bak.existsSync(), isTrue, reason: entry.key);
          expect(bak.readAsBytesSync(), bakBytes, reason: entry.key);
        }
        expect(File('${main.path}.corrupt').existsSync(), isFalse,
            reason: entry.key);
        expect(File('${main.path}.bak.corrupt').existsSync(), isFalse,
            reason: entry.key);
      }
    });

    test(
        'recovers from a valid backup beside an invalid main file and moves '
        'nothing', () async {
      final dir = await _tempDir('prov_heal_bak_ok_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final doc = await _savedDocument(dir);
      final recordPath = _recs(doc)[0]['path'] as String;
      final bak = File('${main.path}.bak');
      bak.writeAsStringSync(jsonEncode(doc));
      const damaged = '{damaged main';
      main.writeAsStringSync(damaged);
      final bakBefore = bak.readAsBytesSync();

      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(index.recordFor(recordPath), isNotNull);
      expect(main.existsSync(), isTrue);
      expect(main.readAsStringSync(), damaged,
          reason: 'a load that succeeded from .bak has no self-heal to do');
      expect(bak.existsSync(), isTrue);
      expect(bak.readAsBytesSync(), bakBefore);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      await index.close();
      expect(main.existsSync(), isTrue);
      expect(main.readAsStringSync(), damaged);
      expect(bak.existsSync(), isTrue);
      expect(bak.readAsBytesSync(), bakBefore);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
    });

    test(
        'an integer schema version other than one keeps the file untouched at '
        'its path through load, flush and close', () async {
      final shape = await _tempDir('prov_heal_version_shape_');
      final base = await _savedDocument(shape);
      final recordPath = _recs(base)[0]['path'] as String;
      for (final version in <int>[0, -1, 2, 3]) {
        final dir = await _tempDir('prov_heal_version_');
        final main = File(p.join(dir.path, 'export_provenance.json'));
        final doc = _copy(base);
        doc['version'] = version;
        main.writeAsStringSync(jsonEncode(doc));
        final before = main.readAsBytesSync();

        final index = ExportProvenanceIndex(enabled: true, debugFile: main);
        await index.load();
        expect(index.isLoaded, isTrue, reason: 'version $version');
        expect(index.loadFailed, isTrue, reason: 'version $version');
        expect(index.recordsForFileId(_fileId), isEmpty,
            reason: 'version $version');
        expect(index.recordFor(recordPath), isNull, reason: 'version $version');
        expect(main.existsSync(), isTrue,
            reason: 'version $version: another build may own this file');
        expect(main.readAsBytesSync(), before, reason: 'version $version');
        expect(File('${main.path}.corrupt').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.corrupt.1').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.bak').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.bak.corrupt').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.tmp').existsSync(), isFalse,
            reason: 'version $version');
        try {
          _record(index, _opusPath(dir), identity: 1);
        } catch (_) {
          // Rejecting the mutation outright is also fail-closed.
        }
        await index.flush();
        expect(main.existsSync(), isTrue, reason: 'version $version');
        expect(main.readAsBytesSync(), before, reason: 'version $version');
        expect(File('${main.path}.corrupt').existsSync(), isFalse,
            reason: 'version $version');
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)).toList(),
          ['export_provenance.json'],
          reason: 'version $version',
        );
        await index.close();
        expect(main.existsSync(), isTrue, reason: 'version $version');
        expect(main.readAsBytesSync(), before, reason: 'version $version');
        expect(File('${main.path}.corrupt').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.corrupt.1').existsSync(), isFalse,
            reason: 'version $version');
        expect(File('${main.path}.tmp').existsSync(), isFalse,
            reason: 'version $version');
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)).toList(),
          ['export_provenance.json'],
          reason: 'version $version',
        );
      }
    });

    test('an unreadable candidate at the main path is left untouched through close',
        () async {
      final dir = await _tempDir('prov_heal_dir_');
      final main = Directory(p.join(dir.path, 'export_provenance.json'));
      main.createSync();
      final sentinel = File(p.join(main.path, 'keep.txt'));
      sentinel.writeAsStringSync('keep me');

      final index = ExportProvenanceIndex(enabled: true, debugFile: main.path);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isTrue);
      expect(index.recordsForFileId(_fileId), isEmpty);
      expect(FileSystemEntity.typeSync(main.path), FileSystemEntityType.directory,
          reason: 'an unreadable candidate is never moved aside or replaced');
      expect(File(main.path).existsSync(), isFalse);
      expect(sentinel.readAsStringSync(), 'keep me');
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.corrupt.1').existsSync(), isFalse);
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json'],
      );
      await index.flush();
      await index.close();
      expect(FileSystemEntity.typeSync(main.path), FileSystemEntityType.directory);
      expect(sentinel.readAsStringSync(), 'keep me');
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.corrupt.1').existsSync(), isFalse);
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(
        dir.listSync().map((entity) => p.basename(entity.path)).toList(),
        ['export_provenance.json'],
      );
    });

    test(
        'an existing corrupt copy name is never overwritten: the next free '
        'numbered copy is used', () async {
      for (final taken in <int>[1, 2]) {
        final dir = await _tempDir('prov_heal_taken_');
        final main = File(p.join(dir.path, 'export_provenance.json'));
        main.writeAsStringSync('{broken main');
        final mainBytes = main.readAsBytesSync();
        final older = <File>[];
        for (var i = 0; i < taken; i++) {
          final name = i == 0 ? '${main.path}.corrupt' : '${main.path}.corrupt.$i';
          final file = File(name);
          file.writeAsStringSync('{older copy $i');
          older.add(file);
        }
        final olderBytes = [
          for (final file in older) file.readAsBytesSync(),
        ];

        final index = ExportProvenanceIndex(enabled: true, debugFile: main);
        await index.load();
        expect(index.loadFailed, isTrue, reason: 'taken=$taken');
        final movedTo = File('${main.path}.corrupt.$taken');
        expect(main.existsSync(), isFalse, reason: 'taken=$taken');
        expect(movedTo.existsSync(), isTrue, reason: 'taken=$taken');
        expect(movedTo.readAsBytesSync(), mainBytes, reason: 'taken=$taken');
        for (var i = 0; i < older.length; i++) {
          expect(older[i].existsSync(), isTrue, reason: 'taken=$taken');
          expect(older[i].readAsBytesSync(), olderBytes[i],
              reason: 'taken=$taken: an existing copy is never overwritten');
        }
        final next = File('${main.path}.corrupt.${taken + 1}');
        expect(next.existsSync(), isFalse, reason: 'taken=$taken');
        expect(File('${main.path}.tmp').existsSync(), isFalse,
            reason: 'taken=$taken');
        expect(File('${main.path}.bak').existsSync(), isFalse,
            reason: 'taken=$taken');
        await index.close();
        expect(movedTo.readAsBytesSync(), mainBytes, reason: 'taken=$taken');
        for (var i = 0; i < older.length; i++) {
          expect(older[i].readAsBytesSync(), olderBytes[i],
              reason: 'taken=$taken');
        }
        expect(next.existsSync(), isFalse, reason: 'taken=$taken');
        expect(main.existsSync(), isFalse, reason: 'taken=$taken');
      }
    });

    test('a first run with no files creates nothing during load', () async {
      final dir = await _tempDir('prov_heal_first_');
      final main = File(p.join(dir.path, 'export_provenance.json'));
      final index = ExportProvenanceIndex(enabled: true, debugFile: main);
      await index.load();
      expect(index.isLoaded, isTrue);
      expect(index.loadFailed, isFalse);
      expect(main.existsSync(), isFalse);
      expect(dir.listSync(), isEmpty);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      await index.close();
      expect(main.existsSync(), isFalse);
      expect(File('${main.path}.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.bak').existsSync(), isFalse);
      expect(File('${main.path}.bak.corrupt').existsSync(), isFalse);
      expect(File('${main.path}.tmp').existsSync(), isFalse);
      expect(dir.listSync(), isEmpty);
    });
  });

  group('mutator argument validation', () {
    test('rejects arguments that cannot yield a schema-valid record without mutating',
        () async {
      final dir = await _tempDir('prov_args_');
      final file = File(p.join(dir.path, 'export_provenance.json'));
      final index = await _enabledIndex(file);
      final path = _opusPath(dir);
      final seeded = _record(
        index,
        path,
        identity: 5,
        sourceVersion: 2,
        sourceBytes: 160,
        bytes: 160,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestA,
        deviceId: 'DEV-A',
        origin: ExportOrigin.ble,
      );
      await index.flush();
      final persistedBefore = file.readAsBytesSync();
      final nextBefore = index.nextIdentity;
      final derivativePath = _wavPath(dir);
      final livePath = _opusPath(dir, _fileId + 1);

      // `ExportFileRole` and `ExportOrigin` are closed enums, so a typed Dart
      // caller cannot pass an out-of-range role or origin; the invalid-shape
      // load cases above pin the rejection of unknown persisted strings.
      void expectRejected(
        String label,
        Object? Function() mutate,
      ) {
        expect(mutate, throwsArgumentError, reason: label);
        final rec = index.recordFor(path)!;
        expect(rec.identity, seeded.identity, reason: label);
        expect(rec.sourceVersion, seeded.sourceVersion, reason: label);
        expect(rec.sourceBytes, seeded.sourceBytes, reason: label);
        expect(rec.bytes, seeded.bytes, reason: label);
        expect(rec.modifiedUs, seeded.modifiedUs, reason: label);
        expect(rec.changedUs, seeded.changedUs, reason: label);
        expect(rec.sampleDigest, seeded.sampleDigest, reason: label);
        expect(rec.origin, seeded.origin, reason: label);
        expect(rec.deviceId, seeded.deviceId, reason: label);
        expect(rec.liveToken, seeded.liveToken, reason: label);
        expect(index.recordsForFileId(_fileId), hasLength(1), reason: label);
        expect(index.recordFor(derivativePath), isNull, reason: label);
        expect(index.recordFor(livePath), isNull, reason: label);
        expect(index.nextIdentity, nextBefore, reason: label);
      }

      ExportProvenanceRecord verified({
        int identity = 5,
        int sourceVersion = 2,
        int sourceBytes = 160,
        int bytes = 160,
        String sampleDigest = _digestA,
      }) =>
          index.recordVerified(
            path: path,
            role: ExportFileRole.opus,
            origin: ExportOrigin.ble,
            identity: identity,
            sourceVersion: sourceVersion,
            sourceBytes: sourceBytes,
            deviceId: 'DEV-A',
            bytes: bytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      ExportProvenanceRecord derivative({
        int identity = 5,
        int sourceVersion = 2,
        int sourceBytes = 160,
        int bytes = 160,
        String sampleDigest = _digestA,
      }) =>
          index.recordDerivative(
            path: derivativePath,
            origin: ExportOrigin.wifi,
            identity: identity,
            sourceVersion: sourceVersion,
            sourceBytes: sourceBytes,
            deviceId: 'DEV-A',
            bytes: bytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      ExportProvenanceRecord liveOpen({
        int bytes = 160,
        int sourceVersion = 1,
        int sourceBytes = 160,
        String sampleDigest = _digestA,
      }) =>
          index.recordLiveOpen(
            path: livePath,
            fileId: _fileId + 1,
            deviceId: 'DEV-A',
            liveToken: 7,
            bytes: bytes,
            sourceVersion: sourceVersion,
            sourceBytes: sourceBytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      ExportProvenanceRecord adoption({
        int bytes = 160,
        String sampleDigest = _digestA,
      }) =>
          index.adoptLegacy(
            path: derivativePath,
            fileId: _fileId,
            role: ExportFileRole.wav,
            deviceId: 'DEV-A',
            bytes: bytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      ExportProvenanceRecord? checkpoint({
        int bytes = 160,
        int sourceBytes = 160,
        String sampleDigest = _digestA,
      }) =>
          index.checkpointLive(
            path: path,
            bytes: bytes,
            sourceBytes: sourceBytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      ExportProvenanceRecord? advance({
        int sourceBytes = 320,
        String sampleDigest = _digestB,
      }) =>
          index.advanceSourceVersion(
            path: path,
            sourceBytes: sourceBytes,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: sampleDigest,
          );

      const shortDigest = '0123456789abcdef0123456789abcde';
      const uppercaseDigest = '0123456789ABCDEF0123456789ABCDEF';
      const nonHexDigest = 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz';
      const badDigest = 'not-a-digest';

      expectRejected('adoptLegacy bytes 0', () => adoption(bytes: 0));
      expectRejected('adoptLegacy bytes -1', () => adoption(bytes: -1));
      expectRejected(
          'adoptLegacy short digest', () => adoption(sampleDigest: shortDigest));
      expectRejected('adoptLegacy uppercase digest',
          () => adoption(sampleDigest: uppercaseDigest));
      expectRejected('adoptLegacy non-hex digest',
          () => adoption(sampleDigest: nonHexDigest));

      expectRejected('recordVerified identity -1',
          () => verified(identity: -1));
      expectRejected('recordVerified sourceVersion 0',
          () => verified(sourceVersion: 0));
      expectRejected('recordVerified sourceVersion -2',
          () => verified(sourceVersion: -2));
      expectRejected('recordVerified sourceBytes 0',
          () => verified(sourceBytes: 0));
      expectRejected('recordVerified bytes 0', () => verified(bytes: 0));
      expectRejected('recordVerified bytes -1', () => verified(bytes: -1));
      expectRejected('recordVerified short digest',
          () => verified(sampleDigest: shortDigest));
      expectRejected('recordVerified uppercase digest',
          () => verified(sampleDigest: uppercaseDigest));
      expectRejected('recordVerified non-hex digest',
          () => verified(sampleDigest: nonHexDigest));
      expectRejected('recordVerified bad digest',
          () => verified(sampleDigest: badDigest));

      expectRejected('recordDerivative identity -1',
          () => derivative(identity: -1));
      expectRejected('recordDerivative sourceVersion 0',
          () => derivative(sourceVersion: 0));
      expectRejected('recordDerivative sourceBytes 0',
          () => derivative(sourceBytes: 0));
      expectRejected('recordDerivative bytes 0',
          () => derivative(bytes: 0));
      expectRejected('recordDerivative bytes -1',
          () => derivative(bytes: -1));
      expectRejected('recordDerivative short digest',
          () => derivative(sampleDigest: shortDigest));
      expectRejected('recordDerivative uppercase digest',
          () => derivative(sampleDigest: uppercaseDigest));
      expectRejected('recordDerivative non-hex digest',
          () => derivative(sampleDigest: nonHexDigest));

      expectRejected('recordLiveOpen sourceVersion 0',
          () => liveOpen(sourceVersion: 0));
      expectRejected('recordLiveOpen sourceBytes 0',
          () => liveOpen(sourceBytes: 0));
      expectRejected('recordLiveOpen bytes 0', () => liveOpen(bytes: 0));
      expectRejected('recordLiveOpen bytes -1', () => liveOpen(bytes: -1));
      expectRejected('recordLiveOpen short digest',
          () => liveOpen(sampleDigest: shortDigest));
      expectRejected('recordLiveOpen uppercase digest',
          () => liveOpen(sampleDigest: uppercaseDigest));
      expectRejected('recordLiveOpen non-hex digest',
          () => liveOpen(sampleDigest: nonHexDigest));

      expectRejected('checkpointLive bytes 0', () => checkpoint(bytes: 0));
      expectRejected('checkpointLive bytes -1', () => checkpoint(bytes: -1));
      expectRejected('checkpointLive sourceBytes 0',
          () => checkpoint(sourceBytes: 0));
      expectRejected('checkpointLive short digest',
          () => checkpoint(sampleDigest: shortDigest));
      expectRejected('checkpointLive uppercase digest',
          () => checkpoint(sampleDigest: uppercaseDigest));
      expectRejected('checkpointLive non-hex digest',
          () => checkpoint(sampleDigest: nonHexDigest));

      expectRejected('advanceSourceVersion sourceBytes 0',
          () => advance(sourceBytes: 0));
      expectRejected('advanceSourceVersion sourceBytes -1',
          () => advance(sourceBytes: -1));
      expectRejected('advanceSourceVersion short digest',
          () => advance(sampleDigest: shortDigest));
      expectRejected('advanceSourceVersion uppercase digest',
          () => advance(sampleDigest: uppercaseDigest));
      expectRejected('advanceSourceVersion non-hex digest',
          () => advance(sampleDigest: nonHexDigest));

      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(file.readAsBytesSync(), persistedBefore,
          reason: 'rejected mutations must not schedule a write');
      expect(File('${file.path}.bak').existsSync(), isFalse);
      expect(File('${file.path}.tmp').existsSync(), isFalse);

      // Positive control: a schema-valid uncheckpointed checkpoint is accepted.
      final accepted = index.checkpointLive(
        path: path,
        bytes: 160,
        sourceBytes: 160,
        modifiedUs: 0,
        changedUs: 0,
        sampleDigest: '',
      );
      expect(accepted, isNotNull);
      expect(accepted!.modifiedUs, 0);
      expect(accepted.changedUs, 0);
      expect(accepted.sampleDigest, '');
      expect(accepted.sourceVersion, 2, reason: 'a checkpoint keeps the version');
      await index.close();
    });
  });

  group('LocalFileFingerprint provenance getters', () {
    test('sampleDigest is 32 lowercase hex and stable for an unchanged file',
        () async {
      final dir = await _tempDir('prov_fp_stable_');
      final file = File(p.join(dir.path, 'sample.opus'))
        ..writeAsBytesSync(
          List<int>.generate(640, (i) => (i * 13 + 7) & 0xff),
        );
      final first = LocalFileFingerprint.capture(file.path, expectedLength: 640);
      final second =
          LocalFileFingerprint.capture(file.path, expectedLength: 640);
      expect(first, isNotNull);
      expect(second, isNotNull);
      expect(first!.sampleDigest, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(second!.sampleDigest, first.sampleDigest);
      expect(first.stillMatches(file.path), isTrue);
    });

    test('sampleDigest changes when sampled bytes or the file length change',
        () async {
      final dir = await _tempDir('prov_fp_change_');
      final file = File(p.join(dir.path, 'sample.opus'));
      final original = List<int>.generate(4096, (i) => (i * 5 + 1) & 0xff);
      file.writeAsBytesSync(original);
      final baseline = LocalFileFingerprint.capture(
        file.path,
        expectedLength: original.length,
      )!
          .sampleDigest;

      final changed = List<int>.of(original);
      changed[2048] ^= 0xff;
      file.writeAsBytesSync(changed);
      final afterContent = LocalFileFingerprint.capture(
        file.path,
        expectedLength: original.length,
      )!
          .sampleDigest;
      expect(afterContent, isNot(baseline));

      final longer = List<int>.of(original)..add(0x5a);
      file.writeAsBytesSync(longer);
      final afterLength = LocalFileFingerprint.capture(
        file.path,
        expectedLength: longer.length,
      )!
          .sampleDigest;
      expect(afterLength, isNot(afterContent));
      expect(afterLength, isNot(baseline),
          reason: 'same leading bytes with a different length');
    });

    test('sampleDigest changes when a sampled window of a large file changes',
        () async {
      final dir = await _tempDir('prov_fp_large_');
      final file = File(p.join(dir.path, 'large.opus'));
      const length = 256 * 1024;
      final bytes = List<int>.filled(length, 0x2a);
      file.writeAsBytesSync(bytes);
      final before =
          LocalFileFingerprint.capture(file.path, expectedLength: length)!
              .sampleDigest;
      bytes[0] = 0x00;
      file.writeAsBytesSync(bytes);
      final after =
          LocalFileFingerprint.capture(file.path, expectedLength: length)!
              .sampleDigest;
      expect(after, isNot(before));
    });

    test('modifiedUs and changedUs expose the captured file stat', () async {
      final dir = await _tempDir('prov_fp_stat_');
      final file = File(p.join(dir.path, 'stat.opus'))
        ..writeAsBytesSync(
          List<int>.generate(320, (i) => i & 0xff),
          flush: true,
        );
      final fp = LocalFileFingerprint.capture(file.path, expectedLength: 320);
      expect(fp, isNotNull);
      final stat = FileStat.statSync(file.path);
      expect(fp!.modifiedUs, stat.modified.microsecondsSinceEpoch);
      expect(fp.changedUs, stat.changed.microsecondsSinceEpoch);
      expect(fp.modifiedUs, greaterThan(0));
      expect(fp.changedUs, greaterThan(0));
    });
  });
}
