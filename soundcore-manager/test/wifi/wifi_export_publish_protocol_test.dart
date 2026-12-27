// Wi-Fi export journal publish protocol.
//
// These tests pin the transport-level journal protocol of a real
// `WifiExportService` talking to a loopback `ScriptedWifiDevice`:
//  * the seed -> written -> rename -> clear/published ordering of one batch,
//  * what a `written` record contains (digest, pre-rename target stat) and
//    that it is never treated as committed,
//  * the publish commit guard and late cancels (before and after the rename),
//  * digest/stat recovery of `written` records and device binding of legacy
//    journals,
//  * best-effort `published` writes and failed journal clears.
//
// Everything is synthetic: the fake device binds 127.0.0.1 on port 0, frames
// are built in memory, and every disk path lives under a temporary app root.
// Baseline-observable written-record scenarios live in wifi_export_written_record_test.dart.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/wifi/wifi_export_digest.dart';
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

WifiExportService _service({
  WifiExportJournalStore? journal,
  LocalExportPublisher? publisher,
  String? deviceId,
}) {
  final service = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    journal: journal,
    fileDoneGrace: Duration.zero,
    publisher: publisher,
  );
  service.deviceId = deviceId;
  return service;
}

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

/// Journal store that records every write attempt, can gate a write and can
/// fail a write on demand.
///
/// [attemptedItems] keeps the item JSON maps handed to each write call (also
/// for a gated write that has not reached disk yet); [writtenJson] keeps the
/// raw on-disk journal JSON after every completed write.
class _ProbeJournalStore extends WifiExportJournalStore {
  _ProbeJournalStore({this.gateWriteCall});

  /// Block the given write call before it reaches disk.
  final int? gateWriteCall;

  final Completer<void> gateEntered = Completer<void>();
  final Completer<void> gateRelease = Completer<void>();

  final List<List<Map<String, Object?>>> attemptedItems =
      <List<Map<String, Object?>>>[];
  final List<Map<String, Object?>> writtenJson = <Map<String, Object?>>[];

  int writeCalls = 0;
  int clearCalls = 0;
  int? failWriteAt;

  void unblock() {
    if (!gateRelease.isCompleted) gateRelease.complete();
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    attemptedItems.add([
      for (final item in plan.items)
        Map<String, Object?>.from(item.toJson()),
    ]);
    if (gateWriteCall == call) {
      if (!gateEntered.isCompleted) gateEntered.complete();
      await gateRelease.future;
    }
    if (failWriteAt == call) {
      throw StateError('journal write failed');
    }
    await super.write(plan);
    writtenJson.add(_readJournalJson());
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    await super.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_publish_protocol_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'a multi-item batch persists a finished item as published with its digest '
    'and provenance while later items remain pending',
    () async {
      const first = 1718300201;
      const second = 1718300202;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);
      final secondRequested = Completer<void>();
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          if (id == second) {
            if (!secondRequested.isCompleted) secondRequested.complete();
            // Hold the second item so the batch stays interrupted.
            return;
          }
          await _serveFrames(session, id, 1);
        },
      );
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      final service = _service(journal: store, deviceId: 'device-A');
      addTearDown(service.dispose);
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [_entry(first, 1), _entry(second, 1)],
        useSsl: false,
      );
      addTearDown(() async {
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
      });

      await secondRequested.future.timeout(const Duration(seconds: 5));
      expect(device.requestedFileIds, [first, second]);
      expect(
        store.writeCalls,
        3,
        reason: 'seed, written for item 1, published for item 1',
      );
      final seedItems = store.attemptedItems[0];
      expect(seedItems.map((item) => item['fileId']).toList(), [first, second]);
      for (final item in seedItems) {
        expect(item['state'], isNull);
        expect(item.containsKey('committedBytes'), isFalse);
      }
      expect(store.attemptedItems[1][0]['state'], 'written');
      expect(store.attemptedItems[1][0]['committedBytes'], 160);

      final publishedItems = store.attemptedItems[2];
      final publishedFirst = publishedItems.firstWhere(
        (item) => item['fileId'] == first,
      );
      final pendingSecond = publishedItems.firstWhere(
        (item) => item['fileId'] == second,
      );
      expect(publishedFirst['state'], 'published');
      expect(publishedFirst['committedBytes'], 160);
      expect(publishedFirst['payloadBytes'], 160);
      expect(publishedFirst['contentDigest'], matches(_hex32));
      expect(publishedFirst['identity'], isA<int>());
      expect(publishedFirst['identity'] as int, greaterThanOrEqualTo(1));
      expect(publishedFirst['sourceVersion'], 1);
      expect(pendingSecond, {'fileId': second, 'payloadBytes': 160});

      final disk = store.writtenJson[2];
      expect(disk['deviceId'], 'device-A');
      expect(disk['version'], WifiExportJournalStore.schemaVersion);
      final diskItems = _itemsOf(disk);
      expect(
        diskItems.firstWhere((item) => item['fileId'] == first)['state'],
        'published',
      );
      expect(
        diskItems.firstWhere((item) => item['fileId'] == second),
        {'fileId': second, 'payloadBytes': 160},
      );
      expect(await File(firstPath).readAsBytes(), _expectedPayload(1));
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(await _journalFile().exists(), isTrue);

      final cancelFuture = service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));

      expect(saved, [firstPath]);
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(await File('$secondPath.part').exists(), isFalse);
      expect(store.clearCalls, 0, reason: 'item 2 is still missing');

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      final reloadedFirst = reloaded!.items.firstWhere(
        (item) => item.fileId == first,
      );
      final reloadedSecond = reloaded.items.firstWhere(
        (item) => item.fileId == second,
      );
      expect(reloadedFirst.isCommitted, isTrue);
      expect(reloadedFirst.toJson()['state'], 'published');
      expect(reloadedSecond.isCommitted, isFalse);

      final probe = _service(deviceId: 'device-A');
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, second);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(pending.committedPaths, [firstPath]);
      expect(await _journalFile().exists(), isTrue);

      final resumeDevice = await _deviceFor(frames: 1);
      addTearDown(resumeDevice.close);
      final resumed = _service(deviceId: 'device-A');
      addTearDown(resumed.dispose);
      final resumedSaved = await resumed
          .continuePendingBatchTo(resumeDevice.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(
        resumeDevice.requestedFileIds,
        [second],
        reason: 'the persisted published item must not be downloaded again',
      );
      expect(resumedSaved, [firstPath, secondPath]);
      expect(await File(firstPath).readAsBytes(), _expectedPayload(1));
      expect(await File(secondPath).readAsBytes(), _expectedPayload(1));
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'a failed rename after the written record reports the publish failure, '
    'keeps the old target byte-identical and leaves the item resumable',
    () async {
      const fileId = 1718300501;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      final publisher = LocalExportPublisher(
        index: ExportProvenanceIndex(enabled: false),
        beforeCommitSeam: () {
          // The staged file vanishes after the publisher pre-verified it but
          // before the final rename can run.
          final staged = File(partPath);
          if (staged.existsSync()) staged.deleteSync();
        },
      );
      final service = _service(journal: store, publisher: publisher);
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
      expect(
        (failure! as WifiExportFailure).message,
        AppL10n.current.wifiErrorPublishFailed,
      );
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.error, AppL10n.current.wifiErrorPublishFailed);
      expect(service.current.savedPaths, isEmpty);
      expect(
        store.writeCalls,
        2,
        reason: 'a failed publish must not record a published item',
      );
      expect(store.clearCalls, 0);
      expect(await File(path).readAsBytes(), oldBytes);
      expect(await File(partPath).exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
      expect(await _journalFile().exists(), isTrue);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, fileId);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);

      final retryDevice = await _deviceFor(frames: 1);
      addTearDown(retryDevice.close);
      final resumed = _service();
      addTearDown(resumed.dispose);
      final saved = await resumed
          .continuePendingBatchTo(retryDevice.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(retryDevice.requestedFileIds, [fileId]);
      expect(saved, [path]);
      expect(await File(path).readAsBytes(), _expectedPayload(1));
      expect(await _preservedCopyOf(oldBytes), isNotNull);
      expect(await File(partPath).exists(), isFalse);
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'an identical re-export over an adopted legacy record in a multi-item '
    'batch omits identity and source version and stays committed',
    () async {
      const first = 1718300701;
      const second = 1718300702;
      final firstPath = _root.exportPath(first);
      final bytes = _expectedPayload(1);
      await _writeBytes(firstPath, bytes);
      final stat = FileStat.statSync(firstPath);
      final index = ExportProvenanceIndex(enabled: false);
      final legacy = index.adoptLegacy(
        path: firstPath,
        fileId: first,
        role: ExportFileRole.opus,
        deviceId: 'device-A',
        bytes: 160,
        modifiedUs: stat.modified.microsecondsSinceEpoch,
        changedUs: stat.changed.microsecondsSinceEpoch,
        sampleDigest: wifiExportContentDigestOfBytes(bytes),
      );
      expect(legacy.identity, 0, reason: 'adoption records a legacy identity');

      final secondRequested = Completer<void>();
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          if (id == second) {
            if (!secondRequested.isCompleted) secondRequested.complete();
            return;
          }
          await _serveFrames(session, id, 1);
        },
      );
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      final service = _service(
        journal: store,
        publisher: LocalExportPublisher(index: index),
        deviceId: 'device-A',
      );
      addTearDown(service.dispose);
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [_entry(first, 1), _entry(second, 1)],
        useSsl: false,
      );
      addTearDown(() async {
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
      });

      await secondRequested.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 3);
      final publishedFirst = store.attemptedItems[2].firstWhere(
        (item) => item['fileId'] == first,
      );
      expect(publishedFirst['state'], 'published');
      expect(publishedFirst['committedBytes'], 160);
      expect(publishedFirst['contentDigest'], matches(_hex32));
      expect(
        publishedFirst.containsKey('identity'),
        isFalse,
        reason: 'a legacy identity 0 is not a valid provenance binding',
      );
      expect(publishedFirst.containsKey('sourceVersion'), isFalse);
      final diskFirst = _itemsOf(store.writtenJson[2]).firstWhere(
        (item) => item['fileId'] == first,
      );
      expect(diskFirst['state'], 'published');
      expect(diskFirst.containsKey('identity'), isFalse);
      expect(diskFirst.containsKey('sourceVersion'), isFalse);

      final reloaded = await WifiExportJournalStore().load();
      expect(
        reloaded,
        isNotNull,
        reason: 'the journal written by the batch must still validate',
      );
      final reloadedFirst = reloaded!.items.firstWhere(
        (item) => item.fileId == first,
      );
      expect(reloadedFirst.isCommitted, isTrue);
      expect(reloadedFirst.toJson().containsKey('identity'), isFalse);
      expect(reloadedFirst.toJson().containsKey('sourceVersion'), isFalse);
      final legacyAfter = index.recordFor(firstPath);
      expect(legacyAfter, isNotNull);
      expect(legacyAfter!.identity, 0);
      expect(legacyAfter.sourceVersion, 1);
      expect(legacyAfter.deviceId, 'device-A');

      final cancelFuture = service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));
      expect(saved, [firstPath]);

      final probe = _service(deviceId: 'device-A');
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, second);
      expect(pending.committedPaths, [firstPath]);
      expect(await _journalFile().exists(), isTrue);
    },
  );

  test(
    'recovery promotes written items whose target matches the journaled '
    'digest and re-downloads only the pending item',
    () async {
      const changedId = 1718300801;
      const absentId = 1718300802;
      const pendingId = 1718300803;
      final changedPath = _root.exportPath(changedId);
      final absentPath = _root.exportPath(absentId);
      final pendingPath = _root.exportPath(pendingId);
      final changedBytes = _frameBytes(1);
      final absentBytes = _frameBytes(2);
      await _writeBytes(changedPath, changedBytes);
      await _writeBytes(absentPath, absentBytes);
      final changedStat = FileStat.statSync(changedPath);
      final changedDigest = wifiExportContentDigestOfBytes(changedBytes);
      final absentDigest = wifiExportContentDigestOfBytes(absentBytes);
      await _writeJournalRaw({
        'version': WifiExportJournalStore.schemaVersion,
        'updatedAt': 'synthetic',
        'targetDir': _root.exportsDir.path,
        'items': [
          {
            'fileId': changedId,
            'payloadBytes': 160,
            'state': 'written',
            'committedBytes': 160,
            'contentDigest': changedDigest,
            'targetModifiedUs':
                changedStat.modified.microsecondsSinceEpoch - 1,
            'targetChangedUs': changedStat.changed.microsecondsSinceEpoch - 1,
          },
          {
            'fileId': absentId,
            'payloadBytes': 160,
            'state': 'written',
            'committedBytes': 160,
            'contentDigest': absentDigest,
          },
          {'fileId': pendingId, 'payloadBytes': 160},
        ],
      });
      final store = _ProbeJournalStore();
      final probe = _service(journal: store);
      addTearDown(probe.dispose);

      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(
        store.writeCalls,
        0,
        reason: 'recovery with remaining work must not rewrite the journal',
      );
      expect(store.clearCalls, 0);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, pendingId);
      expect(pending.committedPaths, [changedPath, absentPath]);
      final changed = pending.items.firstWhere((i) => i.fileId == changedId);
      final absent = pending.items.firstWhere((i) => i.fileId == absentId);
      for (final promoted in <WifiExportPlanItem>[changed, absent]) {
        expect(promoted.isCommitted, isTrue);
        expect(promoted.committedBytes, 160);
        expect(promoted.toJson()['state'], 'published');
        expect(promoted.toJson().containsKey('identity'), isFalse);
        expect(promoted.toJson().containsKey('sourceVersion'), isFalse);
      }
      expect(changed.toJson()['contentDigest'], changedDigest);
      expect(absent.toJson()['contentDigest'], absentDigest);
      expect(await _journalFile().exists(), isTrue);
      expect(
        _itemsOf(_readJournalJson())
            .firstWhere((item) => item['fileId'] == changedId)['state'],
        'written',
        reason: 'pendingBatch keeps the on-disk written record untouched',
      );

      final resumeDevice = await _deviceFor(frames: 1);
      addTearDown(resumeDevice.close);
      final resumed = _service();
      addTearDown(resumed.dispose);
      final saved = await resumed
          .continuePendingBatchTo(resumeDevice.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(resumeDevice.requestedFileIds, [pendingId]);
      expect(saved, [changedPath, absentPath, pendingPath]);
      expect(await File(changedPath).readAsBytes(), changedBytes);
      expect(await File(absentPath).readAsBytes(), absentBytes);
      expect(await File(pendingPath).readAsBytes(), _expectedPayload(1));
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'a legacy journal is not trusted once the service is bound to a device: '
    'its item is resumed as pending and re-downloaded',
    () async {
      const fileId = 1718301001;
      final path = _root.exportPath(fileId);
      final oldBytes = List<int>.filled(160, 0x66);
      await _writeBytes(path, oldBytes);
      await _writeJournalRaw({
        'version': WifiExportJournalStore.schemaVersion,
        'updatedAt': 'synthetic',
        'targetDir': _root.exportsDir.path,
        'items': [
          {'fileId': fileId, 'payloadBytes': 160, 'committedBytes': 160},
        ],
      });
      final probe = _service(deviceId: 'device-A');
      addTearDown(probe.dispose);

      final pending = await probe.pendingBatch();
      expect(
        pending,
        isNotNull,
        reason:
            'an unbound legacy commit cannot prove which device produced a '
            'same-length file',
      );
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, fileId);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(pending.remainingItems.single.toJson(), {
        'fileId': fileId,
        'payloadBytes': 160,
      });
      expect(await _journalFile().exists(), isTrue);

      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final resumed = _service(deviceId: 'device-A');
      addTearDown(resumed.dispose);
      final saved = await resumed
          .continuePendingBatchTo(device.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(device.requestedFileIds, [fileId]);
      expect(saved, [path]);
      expect(await File(path).readAsBytes(), _expectedPayload(1));
      expect(await _preservedCopyOf(oldBytes), isNotNull);
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'a failed published record write does not fail the publish or block a '
    'later item',
    () async {
      const first = 1718301301;
      const second = 1718301302;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore()..failWriteAt = 3;
      final service = _service(journal: store, deviceId: 'device-A');
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(first, 1), _entry(second, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(store.writeCalls, greaterThanOrEqualTo(3));
      expect(saved, [firstPath, secondPath]);
      expect(await File(firstPath).readAsBytes(), _expectedPayload(1));
      expect(await File(secondPath).readAsBytes(), _expectedPayload(1));
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(await File('$secondPath.part').exists(), isFalse);
      expect(device.requestedFileIds, [first, second]);
      expect(service.current.phase, ExportPhase.done);
      expect(service.current.error, isNull);
      final publishedFirst = store.attemptedItems[2].firstWhere(
        (item) => item['fileId'] == first,
      );
      expect(publishedFirst['state'], 'published');
      expect(publishedFirst['committedBytes'], 160);
      expect(publishedFirst['contentDigest'], matches(_hex32));
      expect(publishedFirst['identity'], isA<int>());
      expect(publishedFirst['sourceVersion'], 1);

      final probe = _service(deviceId: 'device-A');
      addTearDown(probe.dispose);
      expect(await probe.pendingBatch(), isNull);
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test(
    'a cancel during the gated published write leaves the renamed target '
    'committed for recovery',
    () async {
      const first = 1718301401;
      const second = 1718301402;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);
      final secondRequested = Completer<void>();
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          if (id == second) {
            if (!secondRequested.isCompleted) secondRequested.complete();
            return;
          }
          await _serveFrames(session, id, 1);
        },
      );
      addTearDown(device.close);
      final store = _ProbeJournalStore(gateWriteCall: 3);
      final service = _service(journal: store, deviceId: 'device-A');
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [_entry(first, 1), _entry(second, 1)],
        useSsl: false,
      );
      addTearDown(() async {
        store.unblock();
        await service.cancel().timeout(const Duration(seconds: 2));
        try {
          await transfer.timeout(const Duration(seconds: 5));
        } catch (_) {}
      });

      await store.gateEntered.future.timeout(const Duration(seconds: 5));
      expect(
        store.writeCalls,
        3,
        reason: 'the third write is the published record for item 1',
      );
      expect(
        store.attemptedItems[2]
            .firstWhere((item) => item['fileId'] == first)['state'],
        'published',
      );
      expect(
        await File(firstPath).readAsBytes(),
        _expectedPayload(1),
        reason: 'the target rename already happened before the journal write',
      );
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(device.requestedFileIds, [first]);
      expect(secondRequested.isCompleted, isFalse);

      final cancelFuture = service.cancel();
      store.unblock();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));

      expect(saved, [firstPath]);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
      expect(
        await File(firstPath).readAsBytes(),
        _expectedPayload(1),
        reason: 'a committed rename is never rolled back by a late cancel',
      );
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(await File(secondPath).exists(), isFalse);
      expect(await File('$secondPath.part').exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
      expect(await _journalFile().exists(), isTrue);
      final disk = _readJournalJson();
      expect(disk['deviceId'], 'device-A');
      final diskFirst = _itemsOf(disk).firstWhere(
        (item) => item['fileId'] == first,
      );
      expect(diskFirst['state'], 'published');
      expect(diskFirst['committedBytes'], 160);

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(
        reloaded!.items.firstWhere((item) => item.fileId == first).isCommitted,
        isTrue,
      );
      expect(
        reloaded.items.firstWhere((item) => item.fileId == second).isCommitted,
        isFalse,
      );

      final probe = _service(deviceId: 'device-A');
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, second);
      expect(pending.committedPaths, [firstPath]);
      expect(await _journalFile().exists(), isTrue);

      final resumeDevice = await _deviceFor(frames: 1);
      addTearDown(resumeDevice.close);
      final resumed = _service(deviceId: 'device-A');
      addTearDown(resumed.dispose);
      final resumedSaved = await resumed
          .continuePendingBatchTo(resumeDevice.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(resumeDevice.requestedFileIds, [second]);
      expect(resumedSaved, [firstPath, secondPath]);
      expect(await File(secondPath).readAsBytes(), _expectedPayload(1));
      expect(await _journalFile().exists(), isFalse);
      expect(await resumed.pendingBatch(), isNull);
    },
  );

  test(
    'a cancel at the publish commit guard leaves the old target untouched and '
    'the journal written',
    () async {
      const fileId = 1718301501;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      final oldStat = FileStat.statSync(path);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _ProbeJournalStore();
      late final WifiExportService service;
      Future<void>? cancelFuture;
      final publisher = LocalExportPublisher(
        index: ExportProvenanceIndex(enabled: false),
        beforeCommitSeam: () {
          cancelFuture = service.cancel();
        },
      );
      service = _service(journal: store, publisher: publisher);
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(fileId, 1)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      if (cancelFuture != null) {
        await cancelFuture!.timeout(const Duration(seconds: 2));
      }
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
      expect(await File(path).readAsBytes(), oldBytes);
      expect(await File(partPath).exists(), isFalse);
      expect(await _quarantineFiles(), isEmpty);
      expect(
        store.writeCalls,
        2,
        reason: 'the guarded publish must not record a published item',
      );
      expect(store.clearCalls, 0);
      expect(await _journalFile().exists(), isTrue);
      final item = _itemsOf(_readJournalJson()).single;
      expect(item['state'], 'written');
      expect(item['committedBytes'], 160);
      expect(item['contentDigest'], matches(_hex32));
      expect(
        item['targetModifiedUs'],
        oldStat.modified.microsecondsSinceEpoch,
      );
      expect(item['targetChangedUs'], oldStat.changed.microsecondsSinceEpoch);
      expect(service.current.phase, ExportPhase.idle);
      expect(service.current.error, isNull);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.fileId, fileId);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
    },
  );
}
