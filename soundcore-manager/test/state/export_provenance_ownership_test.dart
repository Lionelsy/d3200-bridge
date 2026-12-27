// Local export ownership is bound to the recorder device that produced the
// bytes. The controller's "already saved" answers
// (`hasLocalExportCopy`, `hasLocalExportCopyFresh`,
// `hasCompleteLocalExportCopy`, `unexportedFiles`) may treat a local file as
// the current device's copy only when that device owns it; the file itself
// stays listed and playable (`localPathFor`, `exportedPaths`).
//
// Unrecorded legacy files are adopted for a single known device and never
// become evidence for another device. A same-length replacement voids
// ownership, and the ownership survives a process restart through the
// persisted provenance file.
//
// Everything here is offline and deterministic: a fake `BleService` and a
// fake `BleFilePull` replace the transport, the live stream is fed through
// the controller's documented test seam, and all files live under a
// per-suite temporary root. No device, socket or real port is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
late _FakeBle _ble;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_FakeBle> _bleFakes = <_FakeBle>[];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_export_ownership_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
    for (final file in _provenanceSidecars()) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
    _ble = _FakeBle();
    _bleFakes.add(_ble);
    _controllers.clear();
  });

  tearDown(() async {
    for (final controller in _controllers) {
      try {
        controller.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final ble in _bleFakes) {
      try {
        await ble.close();
      } catch (_) {}
    }
    _bleFakes.clear();
  });

  // ── cross-device ownership ───────────────────────────────────────────

  test('a same-id same-length copy counts only for the device that owns it and stays playable', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    final owner = _device('recorder-A');
    final other = _device('recorder-B');
    c.activeDevice = owner;
    _seedLocal(c, id, path);

    // The single known device adopts the unrecorded file and owns it.
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'the owner device sees its exact local copy',
    );
    expect(c.hasLocalExportCopy(id), isTrue);
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);
    expect(
      c.unexportedFiles.map((f) => f.fileId),
      isNot(contains(id)),
      reason: 'the owner device must not be offered the file as missing',
    );
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));

    // Another recorder can report the very same file id and length.
    c.activeDevice = other;
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'a local copy produced by device A is not device B\'s saved copy',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(
      c.unexportedFiles.map((f) => f.fileId),
      contains(id),
      reason: 'device B must be offered the file as missing',
    );

    // The file itself stays listed and playable for every device.
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));

    // Switching back to the owner finds the recorded ownership intact.
    c.activeDevice = owner;
    expect(c.hasLocalExportCopyFresh(id), isTrue);
  });

  test('replacing the bytes in place at the same length voids ownership for the device', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    c.activeDevice = _device('recorder-A');
    _seedLocal(c, id, path);

    expect(c.hasLocalExportCopyFresh(id), isTrue);
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);

    // Same length, different content and a different modification time.
    _replaceInPlace(path, List<int>.filled(160, 0x22));

    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'a same-length replacement is not the verified recording',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(
      c.localPathFor(id),
      path,
      reason: 'the replaced file stays listed as a local recording',
    );
  });

  test(
      'a non-fresh ownership check content-checks a rewritten file whose cached facts carry a different mtime',
      () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    c.activeDevice = _device('recorder-A');
    _seedLocal(c, id, path);

    expect(c.hasLocalExportCopyFresh(id), isTrue);
    expect(c.hasLocalExportCopy(id), isTrue);

    // Same length, different content and a different modification time.
    _replaceInPlace(path, List<int>.filled(160, 0x22));
    // A sibling write and a guaranteed directory-timestamp change force the
    // cached directory listing to be rebuilt with the rewritten file's mtime.
    _writeOpus(id + 9001);
    await _touchDirectory(Directory(p.dirname(path)));

    expect(
      c.hasLocalExportCopy(id),
      isFalse,
      reason:
          'cached facts with a mismatched mtime must run the content check '
          'instead of trusting the length',
    );
    expect(
      c.localPathFor(id),
      path,
      reason: 'the rewritten file stays listed as a local recording',
    );
  });

  test('an unrecorded legacy file is not a saved copy when two devices are known and stays playable', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final c = _controller();
    final a = _device('recorder-A');
    final b = _device('recorder-B');
    c
      ..activeDevice = a
      ..lastKnownDevice = b;
    _seedLocal(c, id, path);

    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason:
          'an unrecorded file is evidence for no device when two devices '
          'are known',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));

    // The other device is known too; the file is evidence for neither.
    c
      ..lastKnownDevice = a
      ..activeDevice = b;
    expect(c.hasLocalExportCopyFresh(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.localPathFor(id), path);
  });

  test('a renamed legacy file is not a saved copy for another device and stays playable', () async {
    final id = _newFileId();
    final changed = _writeOpus(id, name: '${id}_old.opus', fill: 0x88);
    final c = _controller();
    c
      ..activeDevice = _device('recorder-A')
      ..lastKnownDevice = _device('recorder-B');
    _seedLocal(c, id, changed);

    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'an unrecorded renamed legacy file is nobody\'s evidence',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), changed);
    expect(c.exportedPaths, contains(changed));
  });

  test(
    'a WAV derivative is owned only by the device that recorded it',
    () async {
      final id = _newFileId();
      final wavPath = _writeWav(id, frames: 1);
      final c = _controller();
      final a = _device('recorder-A');
      final b = _device('recorder-B');
      c.activeDevice = a;
      c.files = [_entry(id, frames: 1)];
      c.exportedPaths = [wavPath];
      c.localPathsByFileId[id] = wavPath;

      expect(
        c.hasLocalExportCopyFresh(id),
        isTrue,
        reason:
            'a WAV of the same duration is an exact local copy for its owner',
      );
      expect(await c.hasCompleteLocalExportCopy(id), isTrue);
      expect(c.unexportedFiles.map((f) => f.fileId), isNot(contains(id)));

      c.activeDevice = b;
      expect(
        c.hasLocalExportCopyFresh(id),
        isFalse,
        reason: 'another device cannot claim the WAV as its own copy',
      );
      expect(c.hasLocalExportCopy(id), isFalse);
      expect(await c.hasCompleteLocalExportCopy(id), isFalse);
      expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
      expect(c.localPathFor(id), wavPath);
      expect(c.exportedPaths, contains(wavPath));
    },
  );

  test('a downloaded copy is recorded for the downloading device and rejected for another', () async {
    final id = _newFileId();
    final dir = _root.exportsDir..createSync(recursive: true);
    final path = p.join(dir.path, '$id.opus');
    final pull = _FakePull(
      onPull: (file) async {
        File(path).writeAsBytesSync(List<int>.filled(160, 0x33), flush: true);
        return path;
      },
    );
    final c = _controller(pull: pull);
    c
      ..activeDevice = _device('recorder-A')
      ..lastKnownDevice = _device('recorder-B')
      ..files = [_entry(id, frames: 1)];

    await c.downloadFileOverBle(_entry(id, frames: 1));
    expect(
      c.localPathFor(id),
      path,
      reason: 'the verified download became the local copy',
    );

    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'the downloading device owns the copy it just verified',
    );
    expect(c.hasLocalExportCopy(id), isTrue);
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);
    expect(c.unexportedFiles.map((f) => f.fileId), isNot(contains(id)));

    c.activeDevice = _device('recorder-B');
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'another device with the same id does not own this download',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));
  });

  test('a copy downloaded while no device is known is rejected once a device becomes active', () async {
    final id = _newFileId();
    final dir = _root.exportsDir..createSync(recursive: true);
    final path = p.join(dir.path, '$id.opus');
    final pull = _FakePull(
      onPull: (file) async {
        File(path).writeAsBytesSync(List<int>.filled(160, 0x44), flush: true);
        return path;
      },
    );
    final c = _controller(pull: pull);
    expect(c.activeDevice, isNull);
    expect(c.lastKnownDevice, isNull);
    c.files = [_entry(id, frames: 1)];

    await c.downloadFileOverBle(_entry(id, frames: 1));
    expect(c.localPathFor(id), path);
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason:
          'with no current device an exact local copy is accepted as before',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);

    c.activeDevice = _device('recorder-A');
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason:
          'a download recorded without a source device is evidence for no '
          'device once one becomes active',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));
  });

  test(
    'a symlink to an exact-length file is never adopted as a local copy',
    () async {
      final id = _newFileId();
      final dir = _root.exportsDir..createSync(recursive: true);
      final real = File(p.join(dir.path, 'real_$id.bin'))
        ..writeAsBytesSync(List<int>.filled(160, 0x77), flush: true);
      final linkPath = p.join(dir.path, '$id.opus');
      Link(linkPath).createSync(real.path);

      final c = _controller();
      c.activeDevice = _device('recorder-A');
      _seedLocal(c, id, linkPath);

      expect(
        c.hasLocalExportCopyFresh(id),
        isFalse,
        reason:
            'a symbolic link cannot be fingerprinted for adoption and must be '
            'rejected',
      );
      expect(c.hasLocalExportCopy(id), isFalse);
      expect(await c.hasCompleteLocalExportCopy(id), isFalse);
      expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
      expect(c.localPathFor(id), linkPath);
    },
  );

  // ── live takes ───────────────────────────────────────────────────────

  test('a live take is owned while active and loses ownership when its bytes are replaced after the take ends', () async {
    final id = _newFileId();
    final path = _writeOpus(id, frames: 2);
    final c = _controller();
    final a = _device('recorder-A');
    final b = _device('recorder-B');
    c
      ..activeDevice = a
      ..lastKnownDevice = b
      ..files = [_entry(id, frames: 2)];
    const token = 190001;

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 320,
        takeToken: token,
      ),
    );
    expect(c.localPathFor(id), path);
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason:
          'the active take records the file for its device even when another '
          'device is known',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);

    // The transport ends; the take's bytes are checkpointed.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: id,
        path: path,
        bytesReceived: 320,
        finalizeReason: 'done',
        takeToken: token,
      ),
    );

    // The file is then replaced in place with different content of the same
    // length (and a newer modification time).
    _replaceInPlace(path, List<int>.filled(320, 0x55));

    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason:
          'a post-take same-length replacement is not the verified '
          'recording',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));
  });

  test('a resumed live take with on-disk bytes behind the reported count stays owned by its device only', () async {
    final id = _newFileId();
    final path = _writeOpus(id, frames: 2, fill: 0x66);
    final c = _controller();
    final a = _device('recorder-A');
    final b = _device('recorder-B');
    c
      ..activeDevice = a
      ..lastKnownDevice = b
      ..files = [_entry(id, frames: 2)];
    const token = 190002;

    // First live state of a resumed take: 320 bytes are already on disk.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 320,
        resumedSession: true,
        takeToken: token,
      ),
    );
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'the resumed take record belongs to the active device',
    );

    // The stream reports more bytes than have reached the disk yet: the
    // source version advances while the on-disk facts are not checkpointed.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 480,
        resumedSession: true,
        takeToken: token,
      ),
    );
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason:
          'the growing active take stays owned while its record is '
          'uncheckpointed',
    );
    expect(await c.hasCompleteLocalExportCopy(id), isTrue);

    c.activeDevice = b;
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'another device never owns the active resumed take',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.localPathFor(id), path);
    expect(c.exportedPaths, contains(path));

    // Once the disk catches up and the manifest lists the full size, the
    // same uncheckpointed active take is still owned by its device.
    c.activeDevice = a;
    _replaceInPlace(path, List<int>.filled(480, 0x67));
    c.files = [_entry(id, frames: 3)];
    expect(c.hasLocalExportCopyFresh(id), isTrue);
  });

  // ── persistence and restart ──────────────────────────────────────────

  test('a restarted controller honours the ownership recorded by the previous process', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final a = _device('recorder-A');
    final b = _device('recorder-B');

    // First process: device A is the only known device, so the unrecorded
    // file is adopted and recorded for A.
    final first = _controller(
      load: true,
      persistedDeviceLoader: () async => (bound: false, device: a, info: null),
    );
    await _settleLocalLibrary(first);
    first.files = [_entry(id, frames: 1)];
    expect(first.localPathFor(id), path);
    expect(
      first.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'the single known device adopts the unrecorded legacy export',
    );

    final persisted = await _waitForPersistedProvenance(path);

    // Second process restarts with device B: the very same file and length
    // is not device B's saved copy.
    final second = _controller(
      load: true,
      persistedDeviceLoader: () async => (bound: false, device: b, info: null),
    );
    await _settleLocalLibrary(second);
    second.files = [_entry(id, frames: 1)];
    expect(second.localPathFor(id), path);
    expect(
      second.hasLocalExportCopyFresh(id),
      isFalse,
      reason:
          'the ownership recorded for device A does not carry over to '
          'device B',
    );
    expect(second.hasLocalExportCopy(id), isFalse);
    expect(await second.hasCompleteLocalExportCopy(id), isFalse);
    expect(second.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(
      second.exportedPaths,
      contains(path),
      reason: 'the file stays listed and playable after the restart',
    );

    // A third process restarts with device A and still owns the file.
    final third = _controller(
      load: true,
      persistedDeviceLoader: () async => (bound: false, device: a, info: null),
    );
    await _settleLocalLibrary(third);
    third.files = [_entry(id, frames: 1)];
    expect(third.hasLocalExportCopyFresh(id), isTrue);
    expect(await third.hasCompleteLocalExportCopy(id), isTrue);

    // The persisted record is the adopted legacy record for device A.
    expect(
      persisted,
      isNotNull,
      reason: 'the provenance index is persisted to the support directory',
    );
    final record = _recordForPath(persisted!, path);
    expect(record, isNotNull, reason: 'the adopted path has a record');
    expect(record!['fileId'], id);
    expect(record['role'], 'opus');
    expect(
      record['identity'],
      0,
      reason: 'an adopted legacy file keeps identity 0',
    );
    expect(record['sourceVersion'], 1);
    expect(record['sourceBytes'], 160);
    expect(record['bytes'], 160);
    expect(record['deviceId'], 'recorder-A');
    expect(record['origin'], 'legacy');
  });

  test('a corrupt provenance index fails closed for ownership and is preserved as a corrupt copy', () async {
    final id = _newFileId();
    final path = _writeOpus(id);
    final provenance = _provenanceFile;
    provenance.parent.createSync(recursive: true);
    const corrupt = '{not a provenance document';
    provenance.writeAsStringSync(corrupt, flush: true);

    final c = _controller(
      load: true,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    );
    await _settleLocalLibrary(c);
    c.files = [_entry(id, frames: 1)];

    expect(
      c.localPathFor(id),
      path,
      reason: 'a failed index load still lists the local catalogue',
    );
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason:
          'an unreadable provenance index fails closed instead of trusting '
          'a matching length',
    );
    expect(c.hasLocalExportCopy(id), isFalse);
    expect(await c.hasCompleteLocalExportCopy(id), isFalse);
    expect(c.unexportedFiles.map((f) => f.fileId), contains(id));
    expect(c.exportedPaths, contains(path));

    await Future<void>.delayed(const Duration(milliseconds: 50));
    final corruptCopy = File('${provenance.path}.corrupt');
    expect(
      provenance.existsSync(),
      isFalse,
      reason:
          'a failed load moves the definitely invalid index aside before it '
          'returns',
    );
    expect(corruptCopy.existsSync(), isTrue);
    expect(
      corruptCopy.readAsStringSync(),
      corrupt,
      reason: 'self-heal preserves the damaged bytes verbatim',
    );
    final provenanceNames =
        provenance.parent
            .listSync()
            .map((entity) => p.basename(entity.path))
            .where((name) => name.contains('export_provenance'))
            .toList()
          ..sort();
    expect(provenanceNames, [
      'export_provenance.json.corrupt',
    ], reason: 'a failed load writes no other provenance file');
  });

  test('a corrupt provenance index blocks the background auto transfer while '
      'an explicit download still works', () async {
    final id = _newFileId();
    final dir = _root.exportsDir..createSync(recursive: true);
    final path = p.join(dir.path, '$id.opus');
    final provenance = _provenanceFile;
    provenance.parent.createSync(recursive: true);
    const corrupt = '{not a provenance document';
    provenance.writeAsStringSync(corrupt, flush: true);
    final corruptCopy = File('${provenance.path}.corrupt');

    final pulls = <int>[];
    final pull = _FakePull(
      onPull: (file) async {
        pulls.add(file.fileId);
        File(path).writeAsBytesSync(List<int>.filled(160, 0x5a), flush: true);
        return path;
      },
    );
    final c = _controller(
      load: true,
      pull: pull,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device('recorder-A'), info: null),
    );
    await _settleLocalLibrary(c);
    await _until(() => c.settingsReady, reason: 'settings loaded');
    await _until(
      () => c.activeDevice?.id == 'recorder-A',
      reason: 'persisted device restored',
    );
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..autoRealtime = true
      ..autoGenerateWav = false;

    // An unsolicited single-page inventory lists one file that has no local
    // copy. A healthy controller schedules the background transfer with a
    // short delay; a corrupt provenance index must never start it.
    _ble.emitSingleListPage({id: 20});
    var backgroundPassObserved = false;
    final windowEnd = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(windowEnd)) {
      if (pulls.isNotEmpty) break;
      if (c.autoTransferActive) {
        backgroundPassObserved = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      pulls,
      isEmpty,
      reason:
          'a corrupt provenance index must fail closed for the background '
          'auto transfer instead of re-downloading the library',
    );
    expect(
      backgroundPassObserved,
      isFalse,
      reason: 'the background auto transfer must never become active',
    );
    expect(c.autoTransferActive, isFalse);
    expect(
      provenance.existsSync(),
      isFalse,
      reason: 'the failed load heals the index before the controller returns',
    );
    expect(corruptCopy.existsSync(), isTrue);
    expect(
      corruptCopy.readAsStringSync(),
      corrupt,
      reason: 'the failed index is preserved at the .corrupt path',
    );

    // An explicit download of one file is the user's retry and still works.
    await c.downloadFileOverBle(_entry(id, frames: 1));
    expect(pulls, [id], reason: 'the explicit download is not blocked');
    expect(c.localPathFor(id), path);
    expect(File(path).existsSync(), isTrue);
    expect(c.downloadingFileId, isNull);
    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'a download made while the index could not be loaded is held in '
          'memory and counts as the copy of this device for this session',
    );
    expect(
      provenance.existsSync(),
      isFalse,
      reason: 'an explicit download must not recreate the original path',
    );
    expect(
      corruptCopy.readAsStringSync(),
      corrupt,
      reason: 'an explicit download must not modify the preserved copy',
    );

    // Finishing an explicit download must not re-enable the background pass.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(pulls, [id]);
    expect(provenance.existsSync(), isFalse);
    expect(corruptCopy.readAsStringSync(), corrupt);
  });

  test('a take resumed while its path already has a provenance record adopts '
      'that record for the live take', () async {
    final id = _newFileId();
    final path = _writeOpus(id, frames: 1, fill: 0x44);
    final a = _device('recorder-A');
    final b = _device('recorder-B');

    // A record written by an earlier process: an uncheckpointed legacy record
    // for this exact path (0/0 stats and an empty digest are schema-valid).
    final provenance = _provenanceFile;
    provenance.parent.createSync(recursive: true);
    provenance.writeAsStringSync(
      jsonEncode(<String, Object?>{
        'version': 1,
        'updatedAt': '2026-12-28T00:00:00.000Z',
        'nextIdentity': 1,
        'records': <Object?>[
          <String, Object?>{
            'path': p.normalize(p.absolute(path)),
            'fileId': id,
            'role': 'opus',
            'origin': 'legacy',
            'identity': 0,
            'sourceVersion': 1,
            'sourceBytes': 160,
            'deviceId': 'recorder-A',
            'bytes': 160,
            'modifiedUs': 0,
            'changedUs': 0,
            'sampleDigest': '',
            'liveToken': null,
          },
        ],
      }),
      flush: true,
    );

    final c = _controller(
      load: true,
      persistedDeviceLoader: () async => (bound: false, device: a, info: null),
    );
    await _settleLocalLibrary(c);
    await _until(
      () => c.activeDevice?.id == 'recorder-A',
      reason: 'persisted device restored',
    );
    c.files = [_entry(id, frames: 1)];
    final beforeDoc = _readJsonObject(provenance);
    expect(beforeDoc, isNotNull, reason: 'the pre-written index is valid');
    expect(
      _recordForPath(beforeDoc!, path)?['origin'],
      'legacy',
      reason: 'the record at the path is still the legacy record before resume',
    );

    const token = 190001;
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: id,
        path: path,
        bytesReceived: 160,
        resumedSession: true,
        takeToken: token,
      ),
    );

    final persisted = await _waitForPersistedRecord(
      path,
      (record) => record['origin'] == 'live' && record['liveToken'] == token,
    );
    expect(
      persisted,
      isNotNull,
      reason: 'the resumed take adopts the existing record and persists it',
    );
    final record = _recordForPath(persisted!, path);
    expect(record, isNotNull, reason: 'the persisted index holds the record');
    expect(
      record!['origin'],
      'live',
      reason: 'the resumed live take adopts the record at its path',
    );
    expect(record['liveToken'], token);
    expect(
      record['identity'],
      0,
      reason: 'adoption keeps the record identity and allocates no new one',
    );
    expect(record['sourceVersion'], 1);
    expect(record['sourceBytes'], 160);
    expect(record['bytes'], 160);
    expect(record['deviceId'], 'recorder-A');
    expect(record['fileId'], id);
    expect(record['role'], 'opus');

    expect(
      c.hasLocalExportCopyFresh(id),
      isTrue,
      reason: 'the adopted live take is owned by recorder-A',
    );
    c.activeDevice = b;
    expect(
      c.hasLocalExportCopyFresh(id),
      isFalse,
      reason: 'another device never owns the adopted live take',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

/// A file id well after "now" so timestamp-shaped gates accept it.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

File get _provenanceFile => File(
  p.join(_root.root.path, AppPaths.appDirName, 'export_provenance.json'),
);

List<File> _provenanceSidecars() => [
  _provenanceFile,
  File('${_provenanceFile.path}.bak'),
  File('${_provenanceFile.path}.tmp'),
  File('${_provenanceFile.path}.corrupt'),
  File('${_provenanceFile.path}.bak.corrupt'),
];

RecorderController _controller({
  _FakeBle? ble,
  _FakePull? pull,
  bool load = false,
  PersistedDeviceLoader? persistedDeviceLoader,
}) {
  final c = RecorderController(
    loadPersistedState: load,
    ble: ble ?? _ble,
    blePull: pull,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: persistedDeviceLoader,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  if (!load) {
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
  }
  _controllers.add(c);
  return c;
}

/// Writes raw Opus frames for [fileId] into the exports directory.
String _writeOpus(int fileId, {int frames = 1, int fill = 0x11, String? name}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, name ?? '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(frames * OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

/// Writes a synthetic WAV of [frames] 20 ms frames recognised by the app's
/// own WAV header parser.
String _writeWav(int fileId, {int frames = 1}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.wav');
  File(path).writeAsBytesSync(_wavForOpusFrames(frames), flush: true);
  return path;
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

/// Rewrites [path] with new bytes of the same length and a distinct fixed
/// modification time so cached facts cannot be mistaken for the old file.
void _replaceInPlace(String path, List<int> bytes) {
  File(path).writeAsBytesSync(bytes, flush: true);
  File(path).setLastModifiedSync(DateTime(2020, 1, 1, 12));
}

/// Creates and removes a marker entry until the directory's mtime/ctime
/// advance, so a cached directory listing is guaranteed to be stale.
Future<void> _touchDirectory(Directory dir) async {
  for (var attempt = 0; attempt < 50; attempt++) {
    final before = dir.statSync();
    final marker = File(p.join(dir.path, '.touch-$attempt'))
      ..writeAsStringSync('x');
    marker.deleteSync();
    final after = dir.statSync();
    if (!after.modified.isAtSameMomentAs(before.modified) ||
        !after.changed.isAtSameMomentAs(before.changed)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('could not advance the directory timestamps');
}

/// Seeds the controller's local catalogue and index exactly as a scan would.
void _seedLocal(RecorderController c, int fileId, String path) {
  c.exportedPaths = [path];
  c.localPathsByFileId[fileId] = path;
  c.files = [_entry(fileId, frames: 1)];
}

/// Waits for a load-from-disk controller's initial catalogue scan to finish.
Future<void> _settleLocalLibrary(RecorderController c) async {
  // The constructor starts the scan; give it a turn to mark itself loading
  // before polling for completion.
  await Future<void>.delayed(const Duration(milliseconds: 20));
  await _until(
    () => c.localLibraryLoaded,
    reason: 'local export catalogue loaded',
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Polls the persisted provenance file until it holds a record for [path].
///
/// Returns null when the timeout expires so callers can keep asserting the
/// observable controller behaviour instead of failing on a timeout.
Future<Map<String, Object?>?> _waitForPersistedProvenance(String path) async {
  final file = _provenanceFile;
  final wanted = p.normalize(p.absolute(path));
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (true) {
    final doc = _readJsonObject(file);
    if (doc != null) {
      final records = doc['records'];
      if (records is List) {
        for (final entry in records) {
          if (entry is! Map) continue;
          final raw = entry['path'];
          if (raw is String && p.normalize(p.absolute(raw)) == wanted) {
            return doc;
          }
        }
      }
    }
    if (DateTime.now().isAfter(deadline)) return null;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Polls the persisted provenance file until the record for [path] satisfies
/// [predicate]. Returns the last document read (or null) so a caller can assert
/// the record fields directly instead of only timing out.
Future<Map<String, Object?>?> _waitForPersistedRecord(
  String path,
  bool Function(Map<String, Object?> record) predicate, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final file = _provenanceFile;
  final deadline = DateTime.now().add(timeout);
  Map<String, Object?>? lastDoc;
  while (true) {
    final doc = _readJsonObject(file);
    if (doc != null) lastDoc = doc;
    final record = doc == null ? null : _recordForPath(doc, path);
    if (record != null && predicate(record)) return doc;
    if (DateTime.now().isAfter(deadline)) return lastDoc;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Map<String, Object?>? _readJsonObject(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return Map<String, Object?>.from(decoded);
  } catch (_) {}
  return null;
}

Map<String, Object?>? _recordForPath(Map<String, Object?> doc, String path) {
  final records = doc['records'];
  if (records is! List) return null;
  final wanted = p.normalize(p.absolute(path));
  for (final entry in records) {
    if (entry is! Map) continue;
    final raw = entry['path'];
    if (raw is String && p.normalize(p.absolute(raw)) == wanted) {
      return Map<String, Object?>.from(entry);
    }
  }
  return null;
}

// ── fakes ────────────────────────────────────────────────────────────────

/// Minimal `BleService` stand-in: no platform channel, no device.
class _FakeBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final StreamController<bool> _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;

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

  Future<void> close() async {
    if (!_packets.isClosed) await _packets.close();
    if (!_connection.isClosed) await _connection.close();
  }
}

/// A `BleFilePull` whose pull writes the staged file itself and returns the
/// final path, like the test seam the controller already supports.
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
