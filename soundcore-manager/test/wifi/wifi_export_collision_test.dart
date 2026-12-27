// Wi-Fi export collision handling and the resumable publish boundary.
//
// When a download would replace an export file that already exists with
// different bytes, the old bytes must be preserved under `.quarantine`
// before the new file appears. A resume record written before the final
// rename must never treat a pre-existing same-length file as this run's
// published output.
//
// Every loopback device binds an ephemeral port on 127.0.0.1 (port 0) and
// serves synthetic frames; no real recorder or fixed port is involved.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

late AppTestRoot _root;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _writeBytes(String path, List<int> bytes) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// One 160-byte decrypted payload frame: the Opus TOC marker followed by
/// 159 copies of [fill].
List<int> _frameBytes(int fill) => <int>[0xbc, ...List<int>.filled(159, fill)];

List<int> _expectedPayload(int frames, {List<int>? fills}) => <int>[
  for (var seq = 0; seq < frames; seq++)
    ..._frameBytes(fills == null ? seq + 1 : fills[seq]),
];

OfflineFileEntry _entry(int fileId, int frames) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

Future<void> _serveFrames(
  WifiTestSession session,
  int fileId,
  int frames, {
  List<int>? fills,
}) async {
  session.send(
    rxFrame(
      RxCmd.transportType,
      RxCmd.fileHeadId,
      shortHeadPayload(
        fileId,
        frames * OfflineFileEntry.transportBytesPerFrame,
      ),
    ),
  );
  for (var seq = 0; seq < frames; seq++) {
    session.send(
      rxFrame(
        RxCmd.transportType,
        RxCmd.fileSliceId,
        plainSlicePayload(seq, fill: fills == null ? seq + 1 : fills[seq]),
      ),
    );
  }
  session.send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
}

Future<ScriptedWifiDevice> _deviceFor({required int frames}) =>
    ScriptedWifiDevice.start(
      onRequest: (session, id) => _serveFrames(session, id, frames),
    );

WifiExportService _service({WifiExportJournalStore? journal}) =>
    WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      journal: journal,
      fileDoneGrace: Duration.zero,
    );

Future<List<File>> _quarantineFiles() async {
  final dir = Directory(p.join(_root.exportsDir.path, '.quarantine'));
  if (!await dir.exists()) return const <File>[];
  final files = <File>[];
  await for (final entity in dir.list(recursive: true, followLinks: false)) {
    if (entity is File) files.add(entity);
  }
  files.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
  return files;
}

Future<File?> _preservedCopyOf(List<int> bytes) async {
  for (final file in await _quarantineFiles()) {
    if (_bytesEqual(await file.readAsBytes(), bytes)) return file;
  }
  return null;
}

WifiExportPlan _plan(List<WifiExportPlanItem> items) =>
    WifiExportPlan(targetDir: _root.exportsDir.path, items: items);

Future<void> _writePlan(WifiExportPlan plan) =>
    WifiExportJournalStore().write(plan);

class _GateJournalStore extends WifiExportJournalStore {
  _GateJournalStore({required this.gateWriteCall});

  final int gateWriteCall;
  final Completer<void> writeEntered = Completer<void>();
  final Completer<void> writeRelease = Completer<void>();
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    if (call == gateWriteCall) {
      if (!writeEntered.isCompleted) writeEntered.complete();
      await writeRelease.future;
    }
    await super.write(plan);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    await super.clear();
  }
}

/// Persists the journal write, then blocks before returning to the service:
/// the on-disk record is complete while the rename has not run yet, the state
/// a process can be killed in.
class _PersistThenBlockJournalStore extends WifiExportJournalStore {
  _PersistThenBlockJournalStore({required this.blockWriteCall});

  final int blockWriteCall;
  final Completer<void> persisted = Completer<void>();
  final Completer<void> release = Completer<void>();
  int writeCalls = 0;

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    await super.write(plan);
    if (call == blockWriteCall) {
      if (!persisted.isCompleted) persisted.complete();
      await release.future;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_collision_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test('an existing different-content export of the same length is preserved in quarantine before the new file is published', () async {
    const fileId = 1718100101;
    final path = _root.exportPath(fileId);
    final oldBytes = List<int>.filled(320, 0x55);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 2);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 2)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(2));
    final preserved = await _preservedCopyOf(oldBytes);
    expect(
      preserved,
      isNotNull,
      reason: 'the replaced export bytes must survive under .quarantine',
    );
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
    final probe = _service();
    addTearDown(probe.dispose);
    expect(await probe.pendingBatch(), isNull);
  });

  test('an existing longer export from another recording is preserved when a shorter download replaces it', () async {
    const fileId = 1718100102;
    final path = _root.exportPath(fileId);
    final oldBytes = List<int>.filled(320, 0x55);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    final preserved = await _preservedCopyOf(oldBytes);
    expect(
      preserved,
      isNotNull,
      reason: 'a longer old file is not a fragment of the shorter one',
    );
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
  });

  test('an unrecorded old export matching a strict prefix of the new download is preserved', () async {
    const fileId = 1718100103;
    final path = _root.exportPath(fileId);
    final oldBytes = _frameBytes(1);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 2);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 2)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(2));
    final preserved = await _preservedCopyOf(oldBytes);
    expect(
      preserved,
      isNotNull,
      reason: 'unrecorded old bytes are not proven to be a fragment of the same recording',
    );
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
  });

  test('positive control: an identical existing export is replaced in place without a quarantine copy', () async {
    const fileId = 1718100104;
    final path = _root.exportPath(fileId);
    final bytes = _frameBytes(1);
    await _writeBytes(path, bytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), bytes);
    expect(await _quarantineFiles(), isEmpty);
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
  });

  test('a companion WAV from a previous recording is preserved when a new export is published', () async {
    const fileId = 1718100105;
    final path = _root.exportPath(fileId);
    final wavPath = p.join(_root.exportsDir.path, '$fileId.wav');
    final oldWav = List<int>.filled(320, 0x66);
    await _writeBytes(wavPath, oldWav);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    expect(
      await File(wavPath).exists(),
      isFalse,
      reason: 'the previous recording WAV must leave the canonical path',
    );
    final preserved = await _preservedCopyOf(oldWav);
    expect(preserved, isNotNull);
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.wav\$')),
    );
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
  });

  test('a collision with both an old export and its WAV preserves both before publishing', () async {
    const fileId = 1718100106;
    final path = _root.exportPath(fileId);
    final wavPath = p.join(_root.exportsDir.path, '$fileId.wav');
    final oldOpus = List<int>.filled(320, 0x55);
    final oldWav = List<int>.filled(320, 0x66);
    await _writeBytes(path, oldOpus);
    await _writeBytes(wavPath, oldWav);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    expect(await File(wavPath).exists(), isFalse);
    final opusPreserved = await _preservedCopyOf(oldOpus);
    final wavPreserved = await _preservedCopyOf(oldWav);
    expect(opusPreserved, isNotNull);
    expect(wavPreserved, isNotNull);
    expect(
      p.basename(opusPreserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    expect(
      p.basename(wavPreserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.wav\$')),
    );
    expect(await _quarantineFiles(), hasLength(2));
    expect(await File('$path.part').exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
  });

  test(
    'successive collisions keep every previous export without overwriting',
    () async {
      const fileId = 1718100107;
      final path = _root.exportPath(fileId);
      final oldest = List<int>.filled(160, 0x55);
      await _writeBytes(path, oldest);
      var fill = 1;
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) => _serveFrames(session, id, 1, fills: [fill]),
      );
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);

      final first = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(fileId, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      final firstBytes = _expectedPayload(1, fills: [1]);
      expect(first, [path]);
      expect(await File(path).readAsBytes(), firstBytes);
      expect(await _preservedCopyOf(oldest), isNotNull);

      fill = 9;
      final second = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(fileId, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      final secondBytes = _expectedPayload(1, fills: [9]);
      expect(second, [path]);
      expect(await File(path).readAsBytes(), secondBytes);
      final preservedOldest = await _preservedCopyOf(oldest);
      final preservedFirst = await _preservedCopyOf(firstBytes);
      expect(preservedOldest, isNotNull);
      expect(preservedFirst, isNotNull);
      expect(preservedOldest!.path, isNot(preservedFirst!.path));
      expect(await _quarantineFiles(), hasLength(2));
      expect(await File('$path.part').exists(), isFalse);
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test(
    'a symlink export target is refused and its link target is left untouched',
    () async {
      const fileId = 1718100108;
      final path = _root.exportPath(fileId);
      await _root.exportsDir.create(recursive: true);
      final outside = File(p.join(_root.root.path, 'outside', 'keep.bin'));
      final keepBytes = List<int>.filled(64, 0x42);
      await _writeBytes(outside.path, keepBytes);
      final link = Link(path);
      await link.create(outside.path);
      addTearDown(() async {
        try {
          if (FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.link) {
            await link.delete();
          }
        } catch (_) {}
      });
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);

      Object? failure;
      try {
        await service
            .transferFiles(
              endpoint: device.endpoint,
              files: [_entry(fileId, 1)],
              useSsl: false,
            )
            .timeout(const Duration(seconds: 8));
      } catch (error) {
        failure = error;
      }

      expect(
        failure,
        isA<WifiExportFailure>(),
        reason: 'a symlink target must fail closed as an unsafe publish target',
      );
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.savedPaths, isEmpty);
      expect(
        FileSystemEntity.typeSync(path, followLinks: false),
        FileSystemEntityType.link,
        reason: 'the symlink target stays a link',
      );
      expect(link.targetSync(), outside.path);
      expect(await outside.readAsBytes(), keepBytes);
      expect(await File('$path.part').exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
    },
  );

  test(
    'positive control: a fully published export is reported committed and skipped on resume',
    () async {
      const fileId = 1718100109;
      final path = _root.exportPath(fileId);
      final bytes = _frameBytes(1);
      await _writeBytes(path, bytes);
      await _writePlan(
        _plan([
          const WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
        ]),
      );
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(fileId, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(saved, [path]);
      expect(device.connections, 0);
      expect(device.requestedFileIds, isEmpty);
      expect(await File(path).readAsBytes(), bytes);
      expect(await _journalFile().exists(), isFalse);
      final probe = _service();
      addTearDown(probe.dispose);
      expect(await probe.pendingBatch(), isNull);
    },
  );

  test(
    'positive control: a committed item stays skipped while the rest of the batch downloads',
    () async {
      const first = 1718100110;
      const second = 1718100111;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);
      final firstBytes = List<int>.filled(160, 0x2a);
      await _writeBytes(firstPath, firstBytes);
      await _writePlan(
        _plan([
          const WifiExportPlanItem(
            fileId: first,
            payloadBytes: 160,
            committedBytes: 160,
          ),
          const WifiExportPlanItem(fileId: second, payloadBytes: 160),
        ]),
      );
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) => _serveFrames(session, id, 1),
      );
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(first, 1), _entry(second, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(device.requestedFileIds, [second]);
      expect(saved, [firstPath, secondPath]);
      expect(await File(firstPath).readAsBytes(), firstBytes);
      expect(await File(secondPath).readAsBytes(), _expectedPayload(1));
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test('cancelling before the rename keeps a same-length older file pending on recovery', () async {
    const fileId = 1718100112;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    final oldBytes = List<int>.filled(160, 0x77);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _GateJournalStore(gateWriteCall: 2);
    final service = _service(journal: store);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId, 1)],
      useSsl: false,
    );
    addTearDown(() async {
      if (!store.writeRelease.isCompleted) store.writeRelease.complete();
      await service.cancel().timeout(const Duration(seconds: 2));
      try {
        await transfer.timeout(const Duration(seconds: 5));
      } catch (_) {}
      await service.dispose();
    });

    await store.writeEntered.future.timeout(const Duration(seconds: 5));
    expect(
      store.writeCalls,
      2,
      reason: 'seed is write 1 and the written record is write 2',
    );
    expect(await File(partPath).exists(), isTrue);
    expect(await File(path).readAsBytes(), oldBytes);

    final cancelFuture = service.cancel();
    store.writeRelease.complete();
    final saved = await transfer.timeout(const Duration(seconds: 8));
    await cancelFuture.timeout(const Duration(seconds: 2));

    expect(saved, isEmpty);
    expect(await File(partPath).exists(), isFalse);
    expect(await File(path).readAsBytes(), oldBytes);
    expect(await _journalFile().exists(), isTrue);
    final reloaded = await WifiExportJournalStore().load();
    expect(reloaded, isNotNull);
    expect(reloaded!.items.single.committedBytes, 160);
    expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);

    final probe = _service();
    addTearDown(probe.dispose);
    final pending = await probe.pendingBatch();
    expect(
      pending,
      isNotNull,
      reason: 'a same-length older file is not proof that this run published',
    );
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(await _journalFile().exists(), isTrue);
  });

  test('cancelling before the rename keeps a byte-identical older file pending on recovery', () async {
    const fileId = 1718100113;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    final oldBytes = _frameBytes(1);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _GateJournalStore(gateWriteCall: 2);
    final service = _service(journal: store);
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId, 1)],
      useSsl: false,
    );
    addTearDown(() async {
      if (!store.writeRelease.isCompleted) store.writeRelease.complete();
      await service.cancel().timeout(const Duration(seconds: 2));
      try {
        await transfer.timeout(const Duration(seconds: 5));
      } catch (_) {}
      await service.dispose();
    });

    await store.writeEntered.future.timeout(const Duration(seconds: 5));
    expect(store.writeCalls, 2);
    expect(await File(partPath).exists(), isTrue);

    final cancelFuture = service.cancel();
    store.writeRelease.complete();
    final saved = await transfer.timeout(const Duration(seconds: 8));
    await cancelFuture.timeout(const Duration(seconds: 2));

    expect(saved, isEmpty);
    expect(await File(partPath).exists(), isFalse);
    expect(await File(path).readAsBytes(), oldBytes);
    expect(await _journalFile().exists(), isTrue);
    final probe = _service();
    addTearDown(probe.dispose);
    final pending = await probe.pendingBatch();
    expect(
      pending,
      isNotNull,
      reason: 'identical bytes with an unchanged pre-rename stat are not proof',
    );
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(await _journalFile().exists(), isTrue);
  });

  test('a process exit after the written record and before the rename keeps a same-length older file pending on recovery', () async {
    const fileId = 1718100114;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    final oldBytes = List<int>.filled(160, 0x77);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _PersistThenBlockJournalStore(blockWriteCall: 2);
    final service = _service(journal: store);
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId, 1)],
      useSsl: false,
    );
    addTearDown(() async {
      if (!store.release.isCompleted) store.release.complete();
      final cancel = service.cancel();
      try {
        await transfer.timeout(const Duration(seconds: 5));
      } catch (_) {}
      await cancel.timeout(const Duration(seconds: 2));
      await service.dispose();
    });

    await store.persisted.future.timeout(const Duration(seconds: 5));
    expect(store.writeCalls, 2);
    expect(await File(partPath).exists(), isTrue);
    expect(await File(path).readAsBytes(), oldBytes);

    final probe = _service();
    addTearDown(probe.dispose);
    final pending = await probe.pendingBatch();
    expect(
      pending,
      isNotNull,
      reason: 'the written record must not treat a same-length older file as published',
    );
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(await _journalFile().exists(), isTrue);
    expect(await File(path).readAsBytes(), oldBytes);
  });

  test(
    'a failed rename keeps a same-length older file pending on recovery',
    () async {
      const fileId = 1718100115;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _GateJournalStore(gateWriteCall: 2);
      final service = _service(journal: store);
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [_entry(fileId, 1)],
        useSsl: false,
      );
      addTearDown(() async {
        if (!store.writeRelease.isCompleted) store.writeRelease.complete();
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
        await service.dispose();
      });

      await store.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2);
      expect(await File(partPath).exists(), isTrue);
      // The staged file disappears before the final rename can run.
      await File(partPath).delete();
      store.writeRelease.complete();

      Object? failure;
      try {
        await transfer.timeout(const Duration(seconds: 8));
      } catch (error) {
        failure = error;
      }

      expect(
        failure,
        isNotNull,
        reason: 'a publish whose staged file vanished must not report success',
      );
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.savedPaths, isEmpty);
      expect(await File(path).readAsBytes(), oldBytes);
      expect(await File(partPath).exists(), isFalse);
      expect(await _journalFile().exists(), isTrue);
      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.items.single.committedBytes, 160);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(
        pending,
        isNotNull,
        reason: 'a failed rename must leave the item remaining for resume',
      );
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
      expect(failure, isA<WifiExportFailure>());
    },
  );

  test('positive control: a recovery with the target missing reports the item pending and downloads it again', () async {
    const fileId = 1718100116;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _PersistThenBlockJournalStore(blockWriteCall: 2);
    final service = _service(journal: store);
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId, 1)],
      useSsl: false,
    );
    addTearDown(() async {
      if (!store.release.isCompleted) store.release.complete();
      final cancel = service.cancel();
      try {
        await transfer.timeout(const Duration(seconds: 5));
      } catch (_) {}
      await cancel.timeout(const Duration(seconds: 2));
      await service.dispose();
    });

    await store.persisted.future.timeout(const Duration(seconds: 5));
    expect(store.writeCalls, 2);
    expect(await File(path).exists(), isFalse);

    final probe = _service();
    addTearDown(probe.dispose);
    final pending = await probe.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(await _journalFile().exists(), isTrue);

    // Unwind the interrupted attempt before resuming in a fresh service.
    final cancelFuture = service.cancel();
    store.release.complete();
    expect(await transfer.timeout(const Duration(seconds: 8)), isEmpty);
    await cancelFuture.timeout(const Duration(seconds: 2));
    expect(await File(partPath).exists(), isFalse);
    expect(await _journalFile().exists(), isTrue);

    final nextDevice = await _deviceFor(frames: 1);
    addTearDown(nextDevice.close);
    final resumed = _service();
    addTearDown(resumed.dispose);
    final saved = await resumed
        .continuePendingBatchTo(nextDevice.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 8));

    expect(nextDevice.requestedFileIds, [fileId]);
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    expect(await File(partPath).exists(), isFalse);
    expect(await _journalFile().exists(), isFalse);
    expect(await resumed.pendingBatch(), isNull);
  });
}
