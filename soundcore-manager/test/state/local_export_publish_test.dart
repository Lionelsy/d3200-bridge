// Unit contract for the shared atomic publish entry of offline exports.
//
// Every verified offline download (BLE or Wi-Fi) is staged as a complete file
// and then handed to one publisher that decides, against the recorded
// provenance and the bytes already at the target path, whether to create,
// replace an identical copy, repair a proven fragment in place, or preserve
// the old bytes before publishing. The decision and the rename happen in one
// synchronous commit turn after the caller's guard, so a late cancellation can
// never change a byte of the existing target, and a failed preservation leaves
// the old bytes untouched.
//
// Everything here runs against private temporary directories and synthetic
// bytes. Nothing touches a device, a socket or a real export.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const int _fileId = 1700000123;
const String _deviceA = 'DEV-A';
const String _deviceB = 'DEV-B';

String _norm(String path) => p.normalize(p.absolute(path));

List<int> _bytes(int length, int seed) =>
    List<int>.generate(length, (i) => (seed + i * 7) & 0xff);

String _differentDigest(String digest) {
  final first = digest.startsWith('0') ? '1' : '0';
  return '$first${digest.substring(1)}';
}

Future<Directory> _tempDir(String prefix) async {
  final dir = await Directory.systemTemp.createTemp(prefix);
  addTearDown(() async {
    try {
      final quarantine = Directory(p.join(dir.path, '.quarantine'));
      if (quarantine.existsSync()) {
        Process.runSync('chmod', <String>['755', quarantine.path]);
      }
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return dir;
}

String _target(Directory dir) => p.join(dir.path, '$_fileId.opus');

String _wav(Directory dir) => p.join(dir.path, '$_fileId.wav');

String _quarantineDir(Directory dir) => p.join(dir.path, '.quarantine');

String _stagePath(Directory dir) {
  final stageDir = Directory(p.join(dir.path, 'stage'))
    ..createSync(recursive: true);
  return p.join(stageDir.path, '$_fileId.opus.part');
}

File _stage(Directory dir, List<int> bytes) =>
    File(_stagePath(dir))..writeAsBytesSync(bytes, flush: true);

List<File> _quarantineFiles(Directory dir) {
  final quarantine = Directory(_quarantineDir(dir));
  if (!quarantine.existsSync()) return const <File>[];
  return quarantine.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}

LocalFileFingerprint _capture(File file) {
  final length = file.lengthSync();
  final fp = LocalFileFingerprint.capture(file.path, expectedLength: length);
  expect(fp, isNotNull, reason: 'fixture ${file.path} must be fingerprintable');
  return fp!;
}

ExportProvenanceRecord _recordFile(
  ExportProvenanceIndex index,
  File file, {
  required int identity,
  int sourceVersion = 1,
  String? deviceId = _deviceA,
  ExportOrigin origin = ExportOrigin.ble,
  ExportFileRole role = ExportFileRole.opus,
  int? sourceBytes,
}) {
  final fp = _capture(file);
  return index.recordVerified(
    path: file.path,
    role: role,
    origin: origin,
    identity: identity,
    sourceVersion: sourceVersion,
    sourceBytes: sourceBytes ?? fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

Future<LocalExportPublishResult> _publish(
  LocalExportPublisher publisher, {
  required String stagedPath,
  required String targetPath,
  required int expectedBytes,
  ExportOrigin origin = ExportOrigin.ble,
  String? deviceId = _deviceA,
  bool Function()? stillValid,
  int? liveToken,
}) {
  return publisher.publish(
    stagedPath: stagedPath,
    targetPath: targetPath,
    expectedBytes: expectedBytes,
    origin: origin,
    deviceId: deviceId,
    stillValid: stillValid ?? () => true,
    liveToken: liveToken,
  );
}

Matcher _publishFailure(LocalExportPublishFailure kind) => throwsA(
      isA<LocalExportPublishException>().having((e) => e.kind, 'kind', kind),
    );

Future<void> _expectArgumentError(Future<Object?> Function() action) async {
  await expectLater(Future<Object?>.sync(action), throwsArgumentError);
}

void _expectRecordFields(
  ExportProvenanceRecord record, {
  required String path,
  required int identity,
  required int sourceVersion,
  required int sourceBytes,
  required int bytes,
  required String? deviceId,
  required ExportOrigin origin,
  required String sampleDigest,
  int? liveToken,
  ExportFileRole role = ExportFileRole.opus,
}) {
  expect(record.path, _norm(path));
  expect(record.fileId, _fileId);
  expect(record.role, role);
  expect(record.identity, identity);
  expect(record.sourceVersion, sourceVersion);
  expect(record.sourceBytes, sourceBytes);
  expect(record.bytes, bytes);
  expect(record.deviceId, deviceId);
  expect(record.origin, origin);
  expect(record.sampleDigest, sampleDigest);
  expect(record.liveToken, liveToken);
}

void _expectPostRenameStats(ExportProvenanceRecord record, File target) {
  final stat = FileStat.statSync(target.path);
  expect(record.modifiedUs, stat.modified.microsecondsSinceEpoch);
  expect(record.changedUs, stat.changed.microsecondsSinceEpoch);
}

void main() {
  group('publish to a missing target', () {
    test('creates a new file and records a new identity at version 1',
        () async {
      final dir = await _tempDir('pub_create_');
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final stagedFp = _capture(staged);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
        liveToken: 42,
      );

      expect(result.action, LocalExportPublishAction.created);
      expect(result.path, _norm(target));
      expect(result.preservedPath, isNull);
      expect(result.preservedWavPath, isNull);
      expect(File(target).readAsBytesSync(), stagedBytes);
      expect(staged.existsSync(), isFalse,
          reason: 'the staged file was renamed into place');
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(File(_wav(dir)).existsSync(), isFalse);

      final record = result.record;
      expect(record.identity, greaterThanOrEqualTo(1));
      expect(record.identity, isNot(ExportProvenanceIndex.legacyIdentity));
      _expectRecordFields(
        record,
        path: target,
        identity: record.identity,
        sourceVersion: 1,
        sourceBytes: 320,
        bytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        sampleDigest: stagedFp.sampleDigest,
        liveToken: 42,
      );
      _expectPostRenameStats(record, File(target));

      final stored = index.recordFor(target);
      expect(stored, isNotNull);
      _expectRecordFields(
        stored!,
        path: target,
        identity: record.identity,
        sourceVersion: 1,
        sourceBytes: 320,
        bytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        sampleDigest: stagedFp.sampleDigest,
        liveToken: 42,
      );
      expect(index.recordsForFileId(_fileId), hasLength(1));
    });

    test('moves the companion WAV of a previous recording into the quarantine',
        () async {
      final dir = await _tempDir('pub_create_wav_');
      final target = _target(dir);
      final oldWavBytes = _bytes(999, 0x44);
      final wav =
          File(_wav(dir))..writeAsBytesSync(oldWavBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final wavRecord = _recordFile(
        index,
        wav,
        identity: 4,
        deviceId: _deviceB,
        role: ExportFileRole.wav,
        sourceBytes: 160,
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.created);
      expect(result.preservedPath, isNull);
      final preservedWav = result.preservedWavPath;
      expect(preservedWav, isNotNull);
      expect(p.equals(p.dirname(preservedWav!), _quarantineDir(dir)), isTrue);
      expect(
        p.basename(preservedWav),
        matches(RegExp(r'^1700000123[.]quarantined-legacy-[0-9]+[.]wav$')),
      );
      expect(File(preservedWav).readAsBytesSync(), oldWavBytes);
      expect(wav.existsSync(), isFalse);
      expect(File(target).readAsBytesSync(), _bytes(320, 0x10));
      expect(
        FileSystemEntity.typeSync(_quarantineDir(dir), followLinks: false),
        FileSystemEntityType.directory,
      );
      expect(_quarantineFiles(dir), hasLength(1));
      expect(index.recordFor(wav.path), isNull,
          reason: 'the old WAV record is forgotten after it moved');
      expect(index.recordFor(preservedWav), isNull);
      expect(index.recordFor(target)!.identity, isNot(wavRecord.identity));
      expect(index.recordFor(target)!.sourceVersion, 1);
      expect(index.recordsForFileId(_fileId), hasLength(1));

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.action, LocalExportPublishAction.created);
      expect(event.targetPath, _norm(target));
      expect(event.fileId, _fileId);
      expect(event.identity, result.record.identity);
      expect(event.record.identity, result.record.identity);
      expect(event.oldTargetMoved, isFalse);
      expect(event.oldTargetPath, isNull);
      expect(event.preservedTargetPath, isNull);
      expect(event.oldWavPath, _norm(wav.path));
      expect(event.preservedWavPath, preservedWav);
      expect(event.oldRecord, isNull);
    });

    test('ignores a stale record at a missing target path when minting the identity',
        () async {
      final dir = await _tempDir('pub_create_stale_record_');
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final old = index.recordVerified(
        path: target,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 5,
        sourceVersion: 2,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: '00ff00ff00ff00ff00ff00ff00ff00ff',
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.created);
      expect(result.record.identity, isNot(old.identity));
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.sourceVersion, 1);
      expect(events.single.oldRecord, isNull);
      expect(events.single.oldTargetMoved, isFalse);
      expect(index.recordsForFileId(_fileId), hasLength(1));
      expect(index.recordFor(target)!.identity, result.record.identity);
    });
  });

  group('byte-identical target', () {
    test('replaces an identical target in place and keeps identity and version for the same device',
        () async {
      final dir = await _tempDir('pub_identical_same_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 7,
        sourceVersion: 2,
        deviceId: _deviceA,
        origin: ExportOrigin.live,
      );
      final staged = _stage(dir, targetBytes);
      final stagedFp = _capture(staged);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.wifi,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.path, _norm(target.path));
      expect(result.preservedPath, isNull);
      expect(result.preservedWavPath, isNull);
      expect(File(target.path).readAsBytesSync(), targetBytes);
      expect(staged.existsSync(), isFalse);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);

      final record = result.record;
      expect(record.identity, oldRecord.identity);
      expect(record.sourceVersion, 2,
          reason: 'an identical replacement keeps the recorded version');
      expect(record.origin, ExportOrigin.wifi,
          reason: 'the record carries the latest verified publish');
      _expectRecordFields(
        record,
        path: target.path,
        identity: oldRecord.identity,
        sourceVersion: 2,
        sourceBytes: 320,
        bytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.wifi,
        sampleDigest: stagedFp.sampleDigest,
      );
      _expectPostRenameStats(record, target);

      final event = events.single;
      expect(event.action, LocalExportPublishAction.replacedIdentical);
      expect(event.oldRecord, isNotNull);
      expect(event.oldRecord!.identity, oldRecord.identity);
      expect(event.oldTargetMoved, isFalse);
      expect(event.oldTargetPath, isNull);
      expect(event.preservedTargetPath, isNull);
      expect(event.oldWavPath, isNull);
      expect(event.preservedWavPath, isNull);
      expect(index.recordsForFileId(_fileId), hasLength(1));
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
    });

    test('mints a new identity for an identical target recorded by another device',
        () async {
      final dir = await _tempDir('pub_identical_other_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 7,
        sourceVersion: 2,
        deviceId: _deviceB,
      );
      final staged = _stage(dir, targetBytes);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.wifi,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.identity, isNot(oldRecord.identity));
      expect(result.record.sourceVersion, 1);
      expect(result.record.deviceId, _deviceA);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse,
          reason: 'identical bytes need no preservation');
      expect(events.single.oldRecord!.identity, oldRecord.identity);
      expect(events.single.oldTargetMoved, isFalse);
      expect(events.single.preservedTargetPath, isNull);
      expect(index.recordsForFileId(_fileId), hasLength(1));
    });

    test('mints a new identity for an identical unrecorded target', () async {
      final dir = await _tempDir('pub_identical_unrecorded_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final staged = _stage(dir, targetBytes);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.sourceVersion, 1);
      expect(result.record.sourceBytes, 320);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(events.single.oldRecord, isNull);
      expect(events.single.oldTargetMoved, isFalse);
      expect(events.single.preservedTargetPath, isNull);
      expect(index.recordFor(target.path)!.identity, result.record.identity);
    });

    test('keeps a device-less record identity when the publish also names no device',
        () async {
      final dir = await _tempDir('pub_identical_null_owner_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: 4,
        sourceVersion: 3,
        sourceBytes: 320,
        deviceId: null,
        bytes: 320,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      final staged = _stage(dir, targetBytes);
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: null,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, 4);
      expect(result.record.sourceVersion, 3);
      expect(result.record.deviceId, isNull);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('keeps an adopted legacy identity when an identical file is republished by the same device',
        () async {
      final dir = await _tempDir('pub_identical_legacy_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.adoptLegacy(
        path: target.path,
        fileId: _fileId,
        role: ExportFileRole.opus,
        deviceId: _deviceA,
        bytes: 320,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      final staged = _stage(dir, targetBytes);
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, ExportProvenanceIndex.legacyIdentity);
      expect(result.record.sourceVersion, 1);
      expect(result.record.deviceId, _deviceA);
      expect(result.record.origin, ExportOrigin.ble);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('treats a stale record as unrecorded so identical bytes mint a new identity',
        () async {
      final dir = await _tempDir('pub_identical_stale_');
      final targetBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      final stale = index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 7,
        sourceVersion: 2,
        sourceBytes: 320,
        deviceId: _deviceA,
        bytes: 320,
        modifiedUs: fp.modifiedUs - 5,
        changedUs: fp.changedUs - 5,
        sampleDigest: _differentDigest(fp.sampleDigest),
      );
      final staged = _stage(dir, targetBytes);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, isNot(stale.identity));
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.sourceVersion, 1);
      expect(events.single.oldRecord, isNull);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target.path)!.identity, result.record.identity);
    });
  });

  group('strict prefix repair', () {
    test('repairs a same-device strict prefix fragment and increments the source version',
        () async {
      final dir = await _tempDir('pub_repair_');
      final targetBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final oldWavBytes = _bytes(999, 0x44);
      final wav = File(_wav(dir))..writeAsBytesSync(oldWavBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final wavRecord = _recordFile(
        index,
        wav,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
        role: ExportFileRole.wav,
        sourceBytes: 160,
      );
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final stagedFp = _capture(staged);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.path, _norm(target.path));
      expect(result.preservedPath, isNull);
      expect(result.preservedWavPath, isNull);
      expect(File(target.path).readAsBytesSync(), stagedBytes);
      expect(staged.existsSync(), isFalse);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse,
          reason: 'a proven fragment repair keeps no preserved copy');
      expect(wav.existsSync(), isTrue,
          reason: 'the companion WAV of the same recording stays in place');
      expect(File(wav.path).readAsBytesSync(), oldWavBytes);
      expect(index.recordFor(wav.path)!.identity, wavRecord.identity);

      final record = result.record;
      expect(record.identity, oldRecord.identity);
      expect(record.sourceVersion, 2,
          reason: 'a fragment repair advances the source version');
      expect(record.sourceBytes, 320);
      _expectRecordFields(
        record,
        path: target.path,
        identity: oldRecord.identity,
        sourceVersion: 2,
        sourceBytes: 320,
        bytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        sampleDigest: stagedFp.sampleDigest,
      );
      _expectPostRenameStats(record, target);

      final event = events.single;
      expect(event.action, LocalExportPublishAction.repairedFragment);
      expect(event.oldRecord, isNotNull);
      expect(event.oldRecord!.identity, oldRecord.identity);
      expect(event.oldTargetMoved, isFalse);
      expect(event.oldTargetPath, isNull);
      expect(event.preservedTargetPath, isNull);
      expect(event.oldWavPath, isNull);
      expect(event.preservedWavPath, isNull);
      expect(event.identity, oldRecord.identity);
      expect(event.record.identity, oldRecord.identity);
    });

    test('upgrades a legacy same-device fragment to a new identity at version 1',
        () async {
      final dir = await _tempDir('pub_repair_legacy_');
      final targetBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.adoptLegacy(
        path: target.path,
        fileId: _fileId,
        role: ExportFileRole.opus,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.identity, isNot(ExportProvenanceIndex.legacyIdentity));
      expect(result.record.sourceVersion, 1,
          reason: 'a legacy fragment upgrade starts a fresh identity version');
      expect(result.record.sourceBytes, 320);
      expect(result.record.bytes, 320);
      expect(result.record.deviceId, _deviceA);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(events.single.oldRecord!.identity, ExportProvenanceIndex.legacyIdentity);
      expect(events.single.oldTargetMoved, isFalse);
      expect(events.single.preservedTargetPath, isNull);
      expect(index.recordFor(target.path)!.identity, result.record.identity);
    });

    test('repairs a strict prefix fragment when neither the record nor the publish names a device',
        () async {
      final dir = await _tempDir('pub_repair_null_owner_');
      final targetBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 3,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: null,
        bytes: 160,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.wifi,
        deviceId: null,
      );

      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, 3);
      expect(result.record.sourceVersion, 2);
      expect(result.record.deviceId, isNull);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('recognises a same-device fragment when the record mtime lags but its digest matches',
        () async {
      final dir = await _tempDir('pub_repair_digest_');
      final targetBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: fp.modifiedUs - 7,
        changedUs: fp.changedUs - 7,
        sampleDigest: fp.sampleDigest,
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, 9);
      expect(result.record.sourceVersion, 2);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('trusts a record whose mtime matches the target snapshot without re-reading content',
        () async {
      final dir = await _tempDir('pub_repair_mtime_');
      final targetBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(targetBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: _differentDigest(fp.sampleDigest),
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, 9);
      expect(result.record.sourceVersion, 2);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });
  });

  group('preserved then created', () {
    test('preserves old bytes when the staged file does not continue the same-device target',
        () async {
      final dir = await _tempDir('pub_preserve_nonprefix_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final stagedFp = _capture(staged);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.path, _norm(target.path));
      final preserved = result.preservedPath;
      expect(preserved, isNotNull);
      expect(p.equals(p.dirname(preserved!), _quarantineDir(dir)), isTrue);
      expect(
        p.basename(preserved),
        matches(RegExp(r'^1700000123[.]quarantined-legacy-[0-9]+[.]opus$')),
      );
      expect(File(preserved).readAsBytesSync(), oldBytes);
      expect(File(target.path).readAsBytesSync(), stagedBytes);
      expect(staged.existsSync(), isFalse);
      expect(result.preservedWavPath, isNull);
      expect(_quarantineFiles(dir), hasLength(1));

      final record = result.record;
      expect(record.identity, greaterThanOrEqualTo(1));
      expect(record.identity, isNot(oldRecord.identity));
      expect(record.sourceVersion, 1);
      expect(record.sourceBytes, 320);
      expect(record.deviceId, _deviceA);
      _expectRecordFields(
        record,
        path: target.path,
        identity: record.identity,
        sourceVersion: 1,
        sourceBytes: 320,
        bytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        sampleDigest: stagedFp.sampleDigest,
      );
      _expectPostRenameStats(record, target);
      expect(index.recordFor(target.path)!.identity, record.identity);
      expect(index.recordFor(preserved), isNull,
          reason: 'preserved bytes are not catalogue records');
      expect(index.recordsForFileId(_fileId), hasLength(1));

      final event = events.single;
      expect(event.action, LocalExportPublishAction.preservedThenCreated);
      expect(event.targetPath, _norm(target.path));
      expect(event.fileId, _fileId);
      expect(event.identity, record.identity);
      expect(event.record.identity, record.identity);
      expect(event.oldTargetMoved, isTrue);
      expect(event.oldTargetPath, _norm(target.path));
      expect(event.preservedTargetPath, preserved);
      expect(event.oldRecord, isNotNull);
      expect(event.oldRecord!.identity, oldRecord.identity);
      expect(event.oldWavPath, isNull);
      expect(event.preservedWavPath, isNull);
    });

    test('preserves the old bytes when the existing target is longer than the staged file',
        () async {
      final dir = await _tempDir('pub_preserve_longer_');
      final oldBytes = _bytes(320, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(160, 0x10);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 160,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(File(target.path).readAsBytesSync(), stagedBytes);
      expect(result.record.identity, isNot(oldRecord.identity));
      expect(result.record.sourceVersion, 1);
      expect(result.record.sourceBytes, 160);
      expect(_quarantineFiles(dir), hasLength(1));
    });

    test('preserves a matching prefix that belongs to another device', () async {
      final dir = await _tempDir('pub_preserve_other_device_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceB,
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(result.record.identity, isNot(oldRecord.identity));
      expect(result.record.sourceVersion, 1);
      expect(result.record.deviceId, _deviceA);
      expect(events.single.oldTargetMoved, isTrue);
      expect(events.single.preservedTargetPath, result.preservedPath);
      expect(events.single.oldRecord!.identity, oldRecord.identity);
    });

    test('preserves an unrecorded target even when it is a strict prefix of the staged file',
        () async {
      final dir = await _tempDir('pub_preserve_unrecorded_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(result.record.identity, greaterThanOrEqualTo(1));
      expect(result.record.sourceVersion, 1);
      expect(result.record.sourceBytes, 320);
      expect(events.single.oldRecord, isNull);
      expect(events.single.oldTargetMoved, isTrue);
      expect(events.single.oldTargetPath, _norm(target.path));
      expect(events.single.preservedTargetPath, result.preservedPath);
    });

    test('preserves the old bytes when the same-device record no longer matches the file on disk',
        () async {
      final dir = await _tempDir('pub_preserve_stale_record_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      final stale = index.recordVerified(
        path: target.path,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: fp.modifiedUs - 5,
        changedUs: fp.changedUs - 5,
        sampleDigest: _differentDigest(fp.sampleDigest),
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated,
          reason: 'a stale record cannot prove the old bytes are the same fragment');
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(result.record.identity, isNot(stale.identity));
      expect(result.record.sourceVersion, 1);
      expect(events.single.oldRecord, isNull);
      expect(events.single.oldTargetMoved, isTrue);
    });

    test('preserves the old bytes when the record at the target path is not an opus record',
        () async {
      final dir = await _tempDir('pub_preserve_wav_role_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final fp = _capture(target);
      final index = ExportProvenanceIndex(enabled: false);
      final wrongRole = index.recordVerified(
        path: target.path,
        role: ExportFileRole.wav,
        origin: ExportOrigin.ble,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: fp.modifiedUs,
        changedUs: fp.changedUs,
        sampleDigest: fp.sampleDigest,
      );
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(result.record.identity, isNot(wrongRole.identity));
      expect(result.record.sourceVersion, 1);
      expect(events.single.oldRecord, isNull);
      expect(events.single.oldTargetMoved, isTrue);
    });

    test('preserves the old target and its companion WAV and reports both paths',
        () async {
      final dir = await _tempDir('pub_preserve_both_');
      final oldOpusBytes = _bytes(320, 0x55);
      final oldWavBytes = _bytes(999, 0x66);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldOpusBytes, flush: true);
      final wav = File(_wav(dir))..writeAsBytesSync(oldWavBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 5,
        sourceVersion: 2,
        deviceId: _deviceA,
      );
      _recordFile(
        index,
        wav,
        identity: 5,
        sourceVersion: 2,
        deviceId: _deviceA,
        role: ExportFileRole.wav,
        sourceBytes: 320,
      );
      final stagedBytes = _bytes(160, 0x11);
      final staged = _stage(dir, stagedBytes);
      final stagedFp = _capture(staged);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target.path,
        expectedBytes: 160,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      final preserved = result.preservedPath;
      final preservedWav = result.preservedWavPath;
      expect(preserved, isNotNull);
      expect(preservedWav, isNotNull);
      expect(p.equals(p.dirname(preserved!), _quarantineDir(dir)), isTrue);
      expect(p.equals(p.dirname(preservedWav!), _quarantineDir(dir)), isTrue);
      expect(
        p.basename(preserved),
        matches(RegExp(r'^1700000123[.]quarantined-legacy-[0-9]+[.]opus$')),
      );
      expect(
        p.basename(preservedWav),
        matches(RegExp(r'^1700000123[.]quarantined-legacy-[0-9]+[.]wav$')),
      );
      expect(File(preserved).readAsBytesSync(), oldOpusBytes);
      expect(File(preservedWav).readAsBytesSync(), oldWavBytes);
      expect(File(target.path).readAsBytesSync(), stagedBytes);
      expect(wav.existsSync(), isFalse);

      expect(index.recordFor(target.path)!.identity, result.record.identity);
      expect(index.recordFor(wav.path), isNull);
      expect(index.recordFor(preserved), isNull);
      expect(index.recordFor(preservedWav), isNull);
      expect(index.recordsForFileId(_fileId), hasLength(1));
      expect(result.record.identity, isNot(oldRecord.identity));
      expect(result.record.sourceVersion, 1);
      expect(result.record.sourceBytes, 160);
      _expectRecordFields(
        result.record,
        path: target.path,
        identity: result.record.identity,
        sourceVersion: 1,
        sourceBytes: 160,
        bytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        sampleDigest: stagedFp.sampleDigest,
      );
      _expectPostRenameStats(result.record, target);
      expect(_quarantineFiles(dir), hasLength(2));

      final event = events.single;
      expect(event.action, LocalExportPublishAction.preservedThenCreated);
      expect(event.targetPath, _norm(target.path));
      expect(event.fileId, _fileId);
      expect(event.identity, result.record.identity);
      expect(event.record.identity, result.record.identity);
      expect(event.oldTargetMoved, isTrue);
      expect(event.oldTargetPath, _norm(target.path));
      expect(event.preservedTargetPath, preserved);
      expect(event.oldWavPath, _norm(wav.path));
      expect(event.preservedWavPath, preservedWav);
      expect(event.oldRecord!.identity, oldRecord.identity);
    });
  });

  group('publish event and hook', () {
    test('reports the committed publish event fields', () async {
      final dir = await _tempDir('pub_event_');
      final staged = _stage(dir, _bytes(320, 0x10));
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.wifi,
        deviceId: _deviceA,
        liveToken: 77,
      );

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.targetPath, _norm(target));
      expect(event.fileId, _fileId);
      expect(event.identity, result.record.identity);
      expect(event.action, LocalExportPublishAction.created);
      expect(event.record.path, _norm(target));
      expect(event.record.identity, result.record.identity);
      expect(event.record.sourceVersion, 1);
      expect(event.record.sourceBytes, 320);
      expect(event.record.sampleDigest, result.record.sampleDigest);
      expect(event.oldTargetPath, isNull);
      expect(event.preservedTargetPath, isNull);
      expect(event.oldWavPath, isNull);
      expect(event.preservedWavPath, isNull);
      expect(event.oldRecord, isNull);
      expect(event.oldTargetMoved, isFalse);
      expect(result.record.liveToken, 77);
    });

    test('swallows a throwing publish hook after the commit', () async {
      final dir = await _tempDir('pub_hook_throws_');
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      var hookCalls = 0;
      final publisher = LocalExportPublisher(
        index: index,
        onPublished: (_) {
          hookCalls++;
          throw StateError('hook failure');
        },
      );

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );

      expect(hookCalls, 1);
      expect(result.action, LocalExportPublishAction.created);
      expect(File(target).readAsBytesSync(), stagedBytes);
      expect(staged.existsSync(), isFalse);
      expect(index.recordFor(target)!.identity, result.record.identity);
    });
  });

  group('commit seam and guard', () {
    test('calls the commit seam and the guard once each, in order, before the hook',
        () async {
      final dir = await _tempDir('pub_order_');
      final staged = _stage(dir, _bytes(320, 0x10));
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final calls = <String>[];
      var guardCalls = 0;
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => calls.add('seam'),
        onPublished: (_) => calls.add('hook'),
      );

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        stillValid: () {
          guardCalls++;
          calls.add('guard');
          return true;
        },
      );

      expect(result.action, LocalExportPublishAction.created);
      expect(calls, ['seam', 'guard', 'hook']);
      expect(guardCalls, 1);
    });

    test('runs the guard synchronously immediately before the rename and record',
        () async {
      final dir = await _tempDir('pub_sync_guard_');
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      var targetAtYield = false;
      var recordAtYield = false;
      final publisher = LocalExportPublisher(index: index);

      final result = await _publish(
        publisher,
        stagedPath: staged.path,
        targetPath: target,
        expectedBytes: 320,
        stillValid: () {
          scheduleMicrotask(() {
            // Any await between the guard and the commit would let this run
            // before the rename and before the record is written.
            if (File(staged.path).existsSync()) File(staged.path).deleteSync();
            targetAtYield = File(target).existsSync();
            recordAtYield = index.recordFor(target) != null;
          });
          return true;
        },
      );

      expect(result.action, LocalExportPublishAction.created);
      expect(File(target).readAsBytesSync(), stagedBytes);
      expect(targetAtYield, isTrue,
          reason: 'the rename must happen in the same synchronous turn as the guard');
      expect(recordAtYield, isTrue,
          reason: 'the record must be committed in the same synchronous turn as the rename');
    });

    test('a cancel signalled at the seam leaves the old target byte-identical',
        () async {
      final dir = await _tempDir('pub_seam_cancel_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      var cancelled = false;
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => cancelled = true,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
          stillValid: () => !cancelled,
        ),
        throwsA(isA<LocalExportPublishCancelled>()),
      );

      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
    });

    test('a target mutated by the guard itself is rejected as targetChanged',
        () async {
      final dir = await _tempDir('pub_guard_mutates_');
      final target = File(_target(dir))
        ..writeAsBytesSync(_bytes(160, 0x10), flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
          stillValid: () {
            File(target.path).writeAsBytesSync(_bytes(77, 0x22), flush: true);
            return true;
          },
        ),
        _publishFailure(LocalExportPublishFailure.targetChanged),
      );

      expect(File(target.path).readAsBytesSync(), _bytes(77, 0x22),
          reason: 'the guard runs before the target recheck');
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('a false guard cancels without mutating the old target', () async {
      final dir = await _tempDir('pub_cancel_old_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      var guardCalls = 0;
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
          stillValid: () {
            guardCalls++;
            return false;
          },
        ),
        throwsA(isA<LocalExportPublishCancelled>()),
      );

      expect(guardCalls, 1);
      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
      expect(index.recordsForFileId(_fileId), hasLength(1));
    });

    test('cancelling a publish to a missing target leaves no target file',
        () async {
      final dir = await _tempDir('pub_cancel_new_');
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target,
          expectedBytes: 320,
          stillValid: () => false,
        ),
        throwsA(isA<LocalExportPublishCancelled>()),
      );

      expect(File(target).existsSync(), isFalse);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target), isNull);
      expect(staged.parent.listSync(), hasLength(1));
    });

    test('the seam cancellation precedes the guard and suppresses the target recheck',
        () async {
      final dir = await _tempDir('pub_cancel_order_');
      final target = File(_target(dir))
        ..writeAsBytesSync(_bytes(160, 0x10), flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final calls = <String>[];
      var cancelled = false;
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () {
          calls.add('seam');
          cancelled = true;
          File(target.path).writeAsBytesSync(_bytes(77, 0x22), flush: true);
        },
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
          stillValid: () {
            calls.add('guard');
            return !cancelled;
          },
        ),
        throwsA(isA<LocalExportPublishCancelled>()),
      );

      expect(calls, ['seam', 'guard']);
      expect(File(target.path).readAsBytesSync(), _bytes(77, 0x22));
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('a target changed after the snapshot aborts with targetChanged',
        () async {
      final dir = await _tempDir('pub_target_changed_');
      final target = File(_target(dir))
        ..writeAsBytesSync(_bytes(160, 0x10), flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () {
          File(target.path).writeAsBytesSync(_bytes(77, 0x22), flush: true);
        },
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.targetChanged),
      );

      expect(File(target.path).readAsBytesSync(), _bytes(77, 0x22));
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
    });

    test('a target removed after the snapshot aborts with targetChanged',
        () async {
      final dir = await _tempDir('pub_target_removed_');
      final target = File(_target(dir))
        ..writeAsBytesSync(_bytes(160, 0x10), flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () {
          File(target.path).deleteSync();
        },
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.targetChanged),
      );

      expect(File(target.path).existsSync(), isFalse);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('a directory appearing at the target after the snapshot aborts with targetUnsafe',
        () async {
      final dir = await _tempDir('pub_target_dir_appears_');
      final target = File(_target(dir))
        ..writeAsBytesSync(_bytes(160, 0x10), flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () {
          File(target.path).deleteSync();
          Directory(target.path).createSync();
        },
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.targetUnsafe),
      );

      expect(
        FileSystemEntity.typeSync(target.path, followLinks: false),
        FileSystemEntityType.directory,
      );
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });
  });

  group('unsafe and invalid inputs', () {
    test('rejects a symbolic-link target as unsafe', () async {
      final dir = await _tempDir('pub_target_link_');
      final realBytes = _bytes(320, 0x44);
      final real = File(p.join(dir.path, 'real.bin'))
        ..writeAsBytesSync(realBytes, flush: true);
      final target = _target(dir);
      Link(target).createSync(real.path);
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final index = ExportProvenanceIndex(enabled: false);
      var seamCalls = 0;
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => seamCalls++,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.targetUnsafe),
      );

      expect(seamCalls, 0,
          reason: 'the target is rejected during pre-verification');
      expect(
        FileSystemEntity.typeSync(target, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(File(real.path).readAsBytesSync(), realBytes);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target), isNull);
    });

    test('rejects a directory at the target path as unsafe', () async {
      final dir = await _tempDir('pub_target_dir_');
      final target = _target(dir);
      Directory(target).createSync();
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final index = ExportProvenanceIndex(enabled: false);
      var seamCalls = 0;
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => seamCalls++,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.targetUnsafe),
      );

      expect(seamCalls, 0);
      expect(Directory(target).existsSync(), isTrue);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(index.recordFor(target), isNull);
    });

    test('rejects a missing staged file with verifyFailed before the seam',
        () async {
      final dir = await _tempDir('pub_verify_missing_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedPath = _stagePath(dir);
      var seamCalls = 0;
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => seamCalls++,
        onPublished: events.add,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: stagedPath,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.verifyFailed),
      );

      expect(seamCalls, 0);
      expect(events, isEmpty);
      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('rejects a staged file of the wrong length with verifyFailed',
        () async {
      for (final length in <int>[160, 400]) {
        final dir = await _tempDir('pub_verify_len_');
        final stagedBytes = _bytes(length, 0x10);
        final staged = _stage(dir, stagedBytes);
        final target = _target(dir);
        final index = ExportProvenanceIndex(enabled: false);
        final publisher = LocalExportPublisher(index: index);

        await expectLater(
          _publish(
            publisher,
            stagedPath: staged.path,
            targetPath: target,
            expectedBytes: 320,
          ),
          _publishFailure(LocalExportPublishFailure.verifyFailed),
          reason: 'staged length $length',
        );

        expect(File(target).existsSync(), isFalse);
        expect(staged.readAsBytesSync(), stagedBytes,
            reason: 'the publisher never touches the staged file on a throw');
        expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
        expect(index.recordFor(target), isNull);
      }
    });

    test('rejects a symbolic-link staged file with verifyFailed', () async {
      final dir = await _tempDir('pub_verify_link_');
      final realBytes = _bytes(320, 0x44);
      final real = File(p.join(dir.path, 'real.bin'))
        ..writeAsBytesSync(realBytes, flush: true);
      final stagedPath = _stagePath(dir);
      Link(stagedPath).createSync(real.path);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: stagedPath,
          targetPath: target,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.verifyFailed),
      );

      expect(File(target).existsSync(), isFalse);
      expect(
        FileSystemEntity.typeSync(stagedPath, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(File(real.path).readAsBytesSync(), realBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('rejects a directory at the staged path with verifyFailed', () async {
      final dir = await _tempDir('pub_verify_stage_dir_');
      final stagedPath = _stagePath(dir);
      Directory(stagedPath).createSync();
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: stagedPath,
          targetPath: target,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.verifyFailed),
      );

      expect(File(target).existsSync(), isFalse);
      expect(Directory(stagedPath).existsSync(), isTrue);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });

    test('rejects an unreadable staged file with verifyFailed', () async {
      final dir = await _tempDir('pub_verify_unreadable_');
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final chmod = Process.runSync('chmod', <String>['000', staged.path]);
      expect(chmod.exitCode, 0, reason: 'chmod failed: ${chmod.stderr}');
      try {
        final publisher = LocalExportPublisher(index: index);
        await expectLater(
          _publish(
            publisher,
            stagedPath: staged.path,
            targetPath: target,
            expectedBytes: 320,
          ),
          _publishFailure(LocalExportPublishFailure.verifyFailed),
        );
        expect(File(target).existsSync(), isFalse);
        expect(File(staged.path).existsSync(), isTrue);
        expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
        expect(index.recordFor(target), isNull);
      } finally {
        Process.runSync('chmod', <String>['600', staged.path]);
      }
    });

    test('leaves an existing target and its record untouched when pre-verification fails',
        () async {
      final dir = await _tempDir('pub_verify_keeps_old_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      final oldRecord = _recordFile(
        index,
        target,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
      );
      final stagedBytes = _bytes(160, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.verifyFailed),
      );

      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(index.recordFor(target.path)!.identity, oldRecord.identity);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
    });
  });

  group('preservation failures and rollback', () {
    test('aborts with preserveFailed and restores the old target when the companion WAV cannot be moved',
        () async {
      final dir = await _tempDir('pub_preserve_wav_fail_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final wavDir = Directory(_wav(dir))..createSync();
      final wavSentinel = File(p.join(wavDir.path, 'keep.bin'))
        ..writeAsBytesSync(<int>[1, 2, 3], flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(index: index, onPublished: events.add);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.preserveFailed),
      );

      expect(File(target.path).readAsBytesSync(), oldBytes,
          reason: 'the rollback restores the old target');
      expect(File(p.join(wavDir.path, 'keep.bin')).readAsBytesSync(),
          <int>[1, 2, 3]);
      expect(wavSentinel.existsSync(), isTrue);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse,
          reason:
              'the empty quarantine directory created by this publish is removed again');
      expect(events, isEmpty);
    });

    test('does not remove a quarantine directory that existed before a failed preserve',
        () async {
      final dir = await _tempDir('pub_preserve_preexisting_q_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final wavDir = Directory(_wav(dir))..createSync();
      final quarantine = Directory(_quarantineDir(dir))..createSync();
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.preserveFailed),
      );

      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(wavDir.existsSync(), isTrue);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(quarantine.existsSync(), isTrue,
          reason: 'a pre-existing quarantine directory is never removed');
      expect(quarantine.listSync(), isEmpty);
    });

    test('aborts with preserveFailed when the quarantine directory cannot be created',
        () async {
      final dir = await _tempDir('pub_preserve_q_file_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final blocker = File(_quarantineDir(dir))..writeAsStringSync('blocker');
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.preserveFailed),
      );

      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(
        FileSystemEntity.typeSync(_quarantineDir(dir), followLinks: false),
        FileSystemEntityType.file,
      );
      expect(blocker.readAsStringSync(), 'blocker',
          reason: 'the blocking entry is not touched by the failed publish');
      expect(File(_target(dir)).existsSync(), isTrue);
    });

    test('aborts with preserveFailed when the quarantine directory is not writable',
        () async {
      final dir = await _tempDir('pub_preserve_q_readonly_');
      final oldBytes = _bytes(160, 0x10);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldBytes, flush: true);
      final quarantine = Directory(_quarantineDir(dir))..createSync();
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      final stagedBytes = _bytes(320, 0x99);
      final staged = _stage(dir, stagedBytes);
      final publisher = LocalExportPublisher(index: index);
      final chmod = Process.runSync('chmod', <String>['555', quarantine.path]);
      expect(chmod.exitCode, 0, reason: 'chmod failed: ${chmod.stderr}');
      try {
        await expectLater(
          _publish(
            publisher,
            stagedPath: staged.path,
            targetPath: target.path,
            expectedBytes: 320,
          ),
          _publishFailure(LocalExportPublishFailure.preserveFailed),
        );
      } finally {
        Process.runSync('chmod', <String>['755', quarantine.path]);
      }

      expect(File(target.path).readAsBytesSync(), oldBytes);
      expect(File(staged.path).readAsBytesSync(), stagedBytes);
      expect(quarantine.existsSync(), isTrue);
      expect(quarantine.listSync(), isEmpty);
    });

    test('aborts with renameFailed and restores the preserved target and companion WAV',
        () async {
      final dir = await _tempDir('pub_rename_fail_rollback_');
      final oldOpusBytes = _bytes(160, 0x10);
      final oldWavBytes = _bytes(999, 0x44);
      final target = File(_target(dir))
        ..writeAsBytesSync(oldOpusBytes, flush: true);
      final wav = File(_wav(dir))..writeAsBytesSync(oldWavBytes, flush: true);
      final index = ExportProvenanceIndex(enabled: false);
      _recordFile(index, target, identity: 9, sourceVersion: 1, deviceId: _deviceA);
      _recordFile(
        index,
        wav,
        identity: 9,
        sourceVersion: 1,
        deviceId: _deviceA,
        role: ExportFileRole.wav,
        sourceBytes: 160,
      );
      final staged = _stage(dir, _bytes(320, 0x99));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => File(staged.path).deleteSync(),
        onPublished: events.add,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target.path,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.renameFailed),
      );

      expect(File(target.path).readAsBytesSync(), oldOpusBytes);
      expect(File(wav.path).readAsBytesSync(), oldWavBytes);
      expect(wav.existsSync(), isTrue);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse,
          reason:
              'both preserved files are rolled back so the new quarantine directory is empty');
      expect(events, isEmpty);
    });

    test('aborts with renameFailed and leaves no target when the staged file disappears',
        () async {
      final dir = await _tempDir('pub_rename_fail_created_');
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final staged = _stage(dir, _bytes(320, 0x10));
      final events = <ExportPublishEvent>[];
      final publisher = LocalExportPublisher(
        index: index,
        beforeCommitSeam: () => File(staged.path).deleteSync(),
        onPublished: events.add,
      );

      await expectLater(
        _publish(
          publisher,
          stagedPath: staged.path,
          targetPath: target,
          expectedBytes: 320,
        ),
        _publishFailure(LocalExportPublishFailure.renameFailed),
      );

      expect(File(target).existsSync(), isFalse);
      expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      expect(events, isEmpty);
      expect(index.recordFor(target), isNull);
    });
  });

  group('record lifecycle', () {
    test('re-publishing replaces the record and mints a new identity only when bytes change',
        () async {
      final dir = await _tempDir('pub_lifecycle_');
      final target = _target(dir);
      final index = ExportProvenanceIndex(enabled: false);
      final publisher = LocalExportPublisher(index: index);

      final firstBytes = _bytes(160, 0x10);
      final firstStaged = _stage(dir, firstBytes);
      final first = await _publish(
        publisher,
        stagedPath: firstStaged.path,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );
      expect(first.action, LocalExportPublishAction.created);
      final firstIdentity = first.record.identity;
      expect(firstIdentity, greaterThanOrEqualTo(1));
      expect(first.record.liveToken, isNull);
      expect(index.recordsForFileId(_fileId), hasLength(1));

      // Same bytes, same device, other transport: identical replacement keeps
      // the identity and the version.
      final secondStaged = _stage(dir, firstBytes);
      final second = await _publish(
        publisher,
        stagedPath: secondStaged.path,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.wifi,
        deviceId: _deviceA,
      );
      expect(second.action, LocalExportPublishAction.replacedIdentical);
      expect(second.record.identity, firstIdentity);
      expect(second.record.sourceVersion, 1);
      expect(second.record.origin, ExportOrigin.wifi);
      expect(index.recordsForFileId(_fileId), hasLength(1));
      expect(index.recordFor(target)!.origin, ExportOrigin.wifi);

      // Different bytes of the same length from the same device: the old file
      // is preserved and the record carries a fresh identity.
      final thirdBytes = _bytes(160, 0x77);
      final thirdStaged = _stage(dir, thirdBytes);
      final third = await _publish(
        publisher,
        stagedPath: thirdStaged.path,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.ble,
        deviceId: _deviceA,
      );
      expect(third.action, LocalExportPublishAction.preservedThenCreated);
      expect(third.record.identity, isNot(firstIdentity));
      expect(third.record.sourceVersion, 1);
      expect(third.record.sourceBytes, 160);
      expect(File(target).readAsBytesSync(), thirdBytes);
      final preserved = third.preservedPath;
      expect(preserved, isNotNull);
      expect(File(preserved!).readAsBytesSync(), firstBytes);
      expect(index.recordFor(target)!.identity, third.record.identity);
      expect(index.recordFor(preserved), isNull);
      expect(index.recordsForFileId(_fileId), hasLength(1));
    });
  });

  group('argument validation', () {
    test('rejects a non-positive expected length before any I/O or mutation',
        () async {
      for (final bad in <int>[0, -1, -160]) {
        final dir = await _tempDir('pub_args_len_');
        final oldBytes = _bytes(160, 0x10);
        final target = File(_target(dir))
          ..writeAsBytesSync(oldBytes, flush: true);
        final debugFile = File(p.join(dir.path, 'export_provenance.json'));
        final index = ExportProvenanceIndex(enabled: true, debugFile: debugFile);
        await index.load();
        final oldRecord = _recordFile(
          index,
          target,
          identity: 9,
          sourceVersion: 2,
          deviceId: _deviceA,
        );
        await index.flush();
        final persistedBefore = debugFile.readAsBytesSync();
        final nextBefore = index.nextIdentity;
        final stagedBytes = _bytes(160, 0x99);
        final staged = _stage(dir, stagedBytes);
        var seamCalls = 0;
        final events = <ExportPublishEvent>[];
        final publisher = LocalExportPublisher(
          index: index,
          beforeCommitSeam: () => seamCalls++,
          onPublished: events.add,
        );

        await _expectArgumentError(
          () => _publish(
            publisher,
            stagedPath: staged.path,
            targetPath: target.path,
            expectedBytes: bad,
            stillValid: () {
              fail('the guard must not run for expectedBytes=$bad');
            },
          ),
        );

        expect(seamCalls, 0, reason: 'expectedBytes=$bad');
        expect(events, isEmpty, reason: 'expectedBytes=$bad');
        expect(File(target.path).readAsBytesSync(), oldBytes,
            reason: 'expectedBytes=$bad: the target is untouched');
        expect(staged.readAsBytesSync(), stagedBytes,
            reason: 'expectedBytes=$bad: the staged file is untouched');
        expect(Directory(_quarantineDir(dir)).existsSync(), isFalse,
            reason: 'expectedBytes=$bad: no quarantine directory is created');
        final stored = index.recordFor(target.path);
        expect(stored, isNotNull, reason: 'expectedBytes=$bad');
        expect(stored!.identity, oldRecord.identity);
        expect(stored.sourceVersion, oldRecord.sourceVersion);
        expect(stored.sourceBytes, oldRecord.sourceBytes);
        expect(stored.bytes, oldRecord.bytes);
        expect(stored.modifiedUs, oldRecord.modifiedUs);
        expect(stored.changedUs, oldRecord.changedUs);
        expect(stored.sampleDigest, oldRecord.sampleDigest);
        expect(stored.origin, oldRecord.origin);
        expect(stored.deviceId, oldRecord.deviceId);
        expect(index.recordsForFileId(_fileId), hasLength(1));
        expect(index.nextIdentity, nextBefore);
        await ExportProvenanceIndex.debugDrainPendingWrites();
        expect(debugFile.readAsBytesSync(), persistedBefore,
            reason: 'expectedBytes=$bad: rejected arguments schedule no write');
        expect(File('${debugFile.path}.bak').existsSync(), isFalse);
        expect(File('${debugFile.path}.tmp').existsSync(), isFalse);
        await index.close();
      }
    });

    test('rejects a non-positive expected length for a missing target without creating one',
        () async {
      final dir = await _tempDir('pub_args_len_missing_');
      final target = _target(dir);
      final debugFile = File(p.join(dir.path, 'export_provenance.json'));
      final index = ExportProvenanceIndex(enabled: true, debugFile: debugFile);
      await index.load();
      final stagedBytes = _bytes(320, 0x10);
      final staged = _stage(dir, stagedBytes);
      final nextBefore = index.nextIdentity;
      final publisher = LocalExportPublisher(index: index);

      for (final bad in <int>[0, -1]) {
        await _expectArgumentError(
          () => _publish(
            publisher,
            stagedPath: staged.path,
            targetPath: target,
            expectedBytes: bad,
          ),
        );
        expect(File(target).existsSync(), isFalse,
            reason: 'expectedBytes=$bad: no target appears');
        expect(File(staged.path).readAsBytesSync(), stagedBytes);
        expect(index.recordFor(target), isNull);
        expect(index.nextIdentity, nextBefore);
        expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
      }
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(debugFile.existsSync(), isFalse,
          reason: 'rejected arguments must not schedule a write');
      await index.close();
    });

    test('rejects a staged path that equals the target after normalization',
        () async {
      final dir = await _tempDir('pub_args_same_');
      final target = _target(dir);
      final bytes = _bytes(160, 0x10);
      final file = File(target)..writeAsBytesSync(bytes, flush: true);
      final debugFile = File(p.join(dir.path, 'export_provenance.json'));
      final index = ExportProvenanceIndex(enabled: true, debugFile: debugFile);
      await index.load();
      final oldRecord = _recordFile(
        index,
        file,
        identity: 4,
        sourceVersion: 2,
        deviceId: _deviceA,
      );
      await index.flush();
      final persistedBefore = debugFile.readAsBytesSync();
      final nextBefore = index.nextIdentity;
      final base = p.basename(target);
      final variants = <({String staged, String target})>[
        (staged: target, target: target),
        (staged: '${p.dirname(target)}/./$base', target: target),
        (staged: '${p.join(dir.path, 'stage')}/../$base', target: target),
        (staged: target, target: '${p.dirname(target)}/sub/../$base'),
      ];

      for (final variant in variants) {
        var seamCalls = 0;
        final events = <ExportPublishEvent>[];
        final publisher = LocalExportPublisher(
          index: index,
          beforeCommitSeam: () => seamCalls++,
          onPublished: events.add,
        );
        // expectedBytes differs from the actual file length so the rejection
        // must come from argument validation, not from pre-verification.
        await _expectArgumentError(
          () => _publish(
            publisher,
            stagedPath: variant.staged,
            targetPath: variant.target,
            expectedBytes: 320,
            stillValid: () {
              fail('the guard must not run when staged equals target');
            },
          ),
        );

        expect(seamCalls, 0, reason: variant.staged);
        expect(events, isEmpty, reason: variant.staged);
        expect(File(target).readAsBytesSync(), bytes,
            reason: '${variant.staged}: the target is untouched');
        expect(Directory(_quarantineDir(dir)).existsSync(), isFalse);
        final stored = index.recordFor(target);
        expect(stored, isNotNull, reason: variant.staged);
        expect(stored!.identity, oldRecord.identity);
        expect(stored.sourceVersion, oldRecord.sourceVersion);
        expect(stored.sourceBytes, oldRecord.sourceBytes);
        expect(stored.sampleDigest, oldRecord.sampleDigest);
        expect(index.recordsForFileId(_fileId), hasLength(1));
        expect(index.nextIdentity, nextBefore);
      }
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(debugFile.readAsBytesSync(), persistedBefore,
          reason: 'rejected arguments must not schedule a write');
      expect(File('${debugFile.path}.bak').existsSync(), isFalse);
      expect(File('${debugFile.path}.tmp').existsSync(), isFalse);
      await index.close();
    });
  });
}
