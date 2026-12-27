// Wi-Fi export written-record protocol through the real loopback transport.
//
// These tests drive a real `WifiExportService` with a journal store on a
// synthetic loopback device and pin the journal protocol from the outside:
//  * a single item is seeded, recorded as `written` before the rename, then
//    the journal is cleared on success,
//  * cancelling or failing around the written record never treats a
//    same-length pre-existing target as this run's committed output,
//  * a directory squatting on the target path fails the publish as unsafe,
//    leaves it untouched and keeps the item pending,
//  * a legacy journal item stays committed by length alone without a device.
//
// Only the existing public service, journal and loopback harness APIs are
// used here. Scenarios that need the shared publisher seam, the content digest
// helper or provenance-bound items live in `wifi_export_publish_protocol_test.dart`.
//
// Everything is synthetic: the fake device binds 127.0.0.1 on port 0, frames
// are built in memory, and every disk path lives under a temporary app root.

import 'dart:async';
import 'dart:convert';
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

final RegExp _hex32 = RegExp(r'^[0-9a-f]{32}$');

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

Future<void> _writeJournalRaw(Map<String, Object?> raw) async {
  final file = _journalFile();
  await file.parent.create(recursive: true);
  await file.writeAsString(jsonEncode(raw), flush: true);
}

Map<String, Object?> _readJournalJson() {
  final decoded = jsonDecode(_journalFile().readAsStringSync());
  return Map<String, Object?>.from(decoded as Map);
}

List<Map<String, Object?>> _itemsOf(Map<String, Object?> journal) => [
  for (final item in journal['items'] as List)
    Map<String, Object?>.from(item as Map),
];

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
  int frames,
) async {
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
        plainSlicePayload(seq, fill: seq + 1),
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

/// The Chinese ARB template value for [key]. The test process resolves the
/// follow-system locale to Simplified Chinese, so this is the copy the service
/// shows; reading the template keeps this file free of both a hard-coded
/// translation and a generated getter.
String _zhArb(String key) {
  final decoded = jsonDecode(File('lib/l10n/app_zh.arb').readAsStringSync());
  return (decoded as Map<String, dynamic>)[key] as String;
}

/// Journal store that records every write attempt, can gate or block a write,
/// and can fail a write or clear on demand.
///
/// [attemptedItems] keeps the item JSON maps handed to each write call (also
/// for a gated write that has not reached disk yet); [writtenJson] keeps the
/// raw on-disk journal JSON after every completed write.
class _ProbeJournalStore extends WifiExportJournalStore {
  _ProbeJournalStore({this.gateWriteCall, this.blockAfterWriteCall});

  /// Block the given write call before it reaches disk.
  final int? gateWriteCall;

  /// Let the given write call reach disk, then block until released.
  final int? blockAfterWriteCall;

  final Completer<void> gateEntered = Completer<void>();
  final Completer<void> gateRelease = Completer<void>();
  final Completer<void> persisted = Completer<void>();
  final Completer<void> release = Completer<void>();

  final List<List<Map<String, Object?>>> attemptedItems =
      <List<Map<String, Object?>>>[];
  final List<Map<String, Object?>> writtenJson = <Map<String, Object?>>[];

  WifiExportPlan? stored;
  int writeCalls = 0;
  int clearCalls = 0;
  int? failWriteAt;
  bool failClear = false;
  void Function(int call, WifiExportPlan plan)? onWrite;

  void unblock() {
    if (!gateRelease.isCompleted) gateRelease.complete();
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    attemptedItems.add([
      for (final item in plan.items)
        Map<String, Object?>.from(item.toJson()),
    ]);
    onWrite?.call(call, plan);
    if (gateWriteCall == call) {
      if (!gateEntered.isCompleted) gateEntered.complete();
      await gateRelease.future;
    }
    if (failWriteAt == call) {
      throw StateError('journal write failed');
    }
    await super.write(plan);
    stored = plan;
    writtenJson.add(_readJournalJson());
    if (blockAfterWriteCall == call) {
      if (!persisted.isCompleted) persisted.complete();
      await release.future;
    }
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    if (failClear) throw StateError('journal clear failed');
    await super.clear();
    stored = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_written_record_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'a single-item publish writes the seed record and the written record '
    'before the rename, then clears the journal',
    () async {
      const fileId = 1718300101;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      var partAtWrite2 = false;
      var opusAtWrite2 = false;
      store.onWrite = (call, plan) {
        if (call == 2) {
          partAtWrite2 = File(partPath).existsSync();
          opusAtWrite2 = File(path).existsSync();
        }
      };
      final service = _service(journal: store);
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(fileId, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(saved, [path]);
      expect(
        store.writeCalls,
        2,
        reason: 'seed is write 1 and the written record is write 2',
      );
      expect(store.clearCalls, 1);
      expect(store.stored, isNull);

      expect(
        store.attemptedItems[0].single,
        {'fileId': fileId, 'payloadBytes': 160},
        reason: 'the seed write stores the item as pending and state-less',
      );
      final written = store.attemptedItems[1].single;
      expect(written['state'], 'written');
      expect(written['committedBytes'], 160);
      expect(written['payloadBytes'], 160);
      expect(written['contentDigest'], matches(_hex32));
      expect(written.containsKey('identity'), isFalse);
      expect(written.containsKey('sourceVersion'), isFalse);
      expect(written.containsKey('targetModifiedUs'), isFalse);
      expect(written.containsKey('targetChangedUs'), isFalse);

      final disk = _itemsOf(store.writtenJson[1]).single;
      expect(disk['state'], 'written');
      expect(disk['committedBytes'], 160);
      expect(disk['contentDigest'], matches(_hex32));

      expect(partAtWrite2, isTrue, reason: 'the .part exists before the rename');
      expect(opusAtWrite2, isFalse, reason: 'the target appears only after the rename');
      expect(await File(path).length(), 160);
      expect(await File(path).readAsBytes(), _expectedPayload(1));
      expect(await File(partPath).exists(), isFalse);
      expect(await _journalFile().exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
    },
  );

  test(
    'a cancel during the gated written write keeps a same-length old target '
    'byte-identical and the item pending for re-download',
    () async {
      const fileId = 1718300301;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore(gateWriteCall: 2);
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
        store.unblock();
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
        await service.dispose();
      });

      await store.gateEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2);
      final written = store.attemptedItems[1].single;
      expect(written['state'], 'written');
      expect(written['committedBytes'], 160);
      expect(written['contentDigest'], matches(_hex32));
      expect(await File(partPath).length(), 160);
      expect(await File(path).readAsBytes(), oldBytes);

      final cancelFuture = service.cancel();
      store.unblock();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));

      expect(saved, isEmpty);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
      expect(await File(partPath).exists(), isFalse);
      expect(await File(path).readAsBytes(), oldBytes);
      expect(await _journalFile().exists(), isTrue);
      final diskItem = _itemsOf(_readJournalJson()).single;
      expect(diskItem['state'], 'written');
      expect(diskItem['committedBytes'], 160);
      expect(diskItem['contentDigest'], matches(_hex32));

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.items.single.isCommitted, isFalse);
      expect(reloaded.items.single.toJson()['state'], 'written');

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(
        pending,
        isNotNull,
        reason: 'a same-length old target is not proof that this run published',
      );
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, fileId);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
      expect(await File(path).readAsBytes(), oldBytes);

      final retryDevice = await _deviceFor(frames: 1);
      addTearDown(retryDevice.close);
      final resumed = _service();
      addTearDown(resumed.dispose);
      final resumedSaved = await resumed
          .continuePendingBatchTo(retryDevice.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(
        retryDevice.requestedFileIds,
        [fileId],
        reason: 'the pending item must be downloaded again',
      );
      expect(resumedSaved, [path]);
      expect(await File(path).readAsBytes(), _expectedPayload(1));
      expect(await File(partPath).exists(), isFalse);
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'a written record for an unchanged byte-identical pre-existing target '
    'stays pending on recovery',
    () async {
      const fileId = 1718300401;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final bytes = _frameBytes(1);
      await _writeBytes(path, bytes);
      final before = FileStat.statSync(path);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore(blockAfterWriteCall: 2);
      final service = _service(journal: store);
      addTearDown(service.dispose);
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [_entry(fileId, 1)],
        useSsl: false,
      );
      addTearDown(() async {
        store.unblock();
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
      });

      await store.persisted.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2);
      expect(await File(partPath).length(), 160);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);
      expect(item['contentDigest'], matches(_hex32));
      expect(
        item['targetModifiedUs'],
        before.modified.microsecondsSinceEpoch,
        reason: 'the written record keeps the pre-rename target stat',
      );
      expect(item['targetChangedUs'], before.changed.microsecondsSinceEpoch);
      expect(item.containsKey('identity'), isFalse);
      expect(item.containsKey('sourceVersion'), isFalse);
      expect(await File(path).readAsBytes(), bytes);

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
      expect(_itemsOf(_readJournalJson()).single['state'], 'written');

      final cancelFuture = service.cancel();
      store.unblock();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));
      expect(saved, isEmpty);
      expect(await File(partPath).exists(), isFalse);
      expect(await File(path).readAsBytes(), bytes);
      expect(await _journalFile().exists(), isTrue);
    },
  );

  test(
    'a directory squatting on the target path fails the publish as unsafe, '
    'leaves it untouched and keeps the item pending',
    () async {
      const fileId = 1718300601;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      await Directory(path).create(recursive: true);
      final sentinel = File(p.join(path, 'keep.txt'));
      await sentinel.writeAsString('keep', flush: true);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      final service = _service(journal: store);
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

      expect(failure, isA<WifiExportFailure>());
      final expectedMessage = _zhArb('wifiErrorPublishFailed');
      expect((failure! as WifiExportFailure).message, expectedMessage);
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.error, expectedMessage);
      expect(service.current.savedPaths, isEmpty);
      expect(
        FileSystemEntity.typeSync(path, followLinks: false),
        FileSystemEntityType.directory,
      );
      expect(await sentinel.readAsString(), 'keep');
      expect(await File(partPath).exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
      expect(store.writeCalls, 2);
      expect(store.clearCalls, 0);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
    },
  );

  test(
    'positive control: a legacy journal item stays committed by length alone '
    'when no device is bound',
    () async {
      const fileId = 1718300901;
      final path = _root.exportPath(fileId);
      final bytes = List<int>.filled(160, 0x55);
      await _writeBytes(path, bytes);
      await _writeJournalRaw({
        'version': WifiExportJournalStore.schemaVersion,
        'updatedAt': 'synthetic',
        'targetDir': _root.exportsDir.path,
        'items': [
          {'fileId': fileId, 'payloadBytes': 160, 'committedBytes': 160},
        ],
      });
      final probe = _service();
      addTearDown(probe.dispose);

      expect(await probe.pendingBatch(), isNull);
      expect(await _journalFile().exists(), isFalse);
      expect(await File(path).readAsBytes(), bytes);
    },
  );

  test(
    'a failed journal clear after a single-item publish leaves a written '
    'record that reloads as not committed and is promoted by the next '
    'pending probe',
    () async {
      const fileId = 1718301101;
      final path = _root.exportPath(fileId);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore()..failClear = true;
      final service = _service(journal: store);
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
      expect(await File('$path.part').exists(), isFalse);
      expect(service.current.phase, ExportPhase.done);
      expect(
        store.writeCalls,
        2,
        reason: 'a single-item success clears instead of writing a published record',
      );
      expect(store.clearCalls, 1);
      expect(await _journalFile().exists(), isTrue);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);
      expect(item['contentDigest'], matches(_hex32));
      expect(item.containsKey('targetModifiedUs'), isFalse);
      expect(item.containsKey('targetChangedUs'), isFalse);

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(
        reloaded!.items.single.isCommitted,
        isFalse,
        reason: 'a written record is never committed',
      );
      expect(reloaded.items.single.toJson()['state'], 'written');

      final probe = _service();
      addTearDown(probe.dispose);
      expect(await probe.pendingBatch(), isNull);
      expect(await _journalFile().exists(), isFalse);
      expect(await File(path).readAsBytes(), _expectedPayload(1));
    },
  );

  test(
    'a failed journal clear after replacing an old target leaves a written '
    'record that reloads as not committed and is promoted by digest in '
    'pendingBatch',
    () async {
      const fileId = 1718301201;
      final path = _root.exportPath(fileId);
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      await File(path).setLastModified(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final oldStat = FileStat.statSync(path);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore()..failClear = true;
      final service = _service(journal: store);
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
      expect(await File('$path.part').exists(), isFalse);
      expect(store.writeCalls, 2);
      expect(store.clearCalls, 1);
      expect(await _journalFile().exists(), isTrue);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);
      expect(item['contentDigest'], matches(_hex32));
      expect(
        item['targetModifiedUs'],
        oldStat.modified.microsecondsSinceEpoch,
        reason: 'the written record keeps the pre-rename target stat',
      );
      expect(item['targetChangedUs'], oldStat.changed.microsecondsSinceEpoch);

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.items.single.isCommitted, isFalse);

      final probe = _service();
      addTearDown(probe.dispose);
      expect(
        await probe.pendingBatch(),
        isNull,
        reason: 'a matching digest plus a changed target stat proves the rename',
      );
      expect(await _journalFile().exists(), isFalse);
    },
  );
}
