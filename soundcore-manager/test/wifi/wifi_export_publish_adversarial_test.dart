// Interleaving and boundary probes for the Wi-Fi export journal protocol.
//
//  * The content digest is a full-content fingerprint: empty and one-byte
//    payloads, and payloads spanning the 64 KiB read chunk boundary, match the
//    in-memory digest of the same bytes.
//  * A `written` record never commits: recovery promotes it only when the
//    target's full digest matches AND the pre-rename stat no longer describes
//    it; same-length different-content bytes stay pending.
//  * A two-item batch interrupted (cancelled) during the second item's
//    `written` journal write keeps the first item published and committed on
//    recovery, with the second item pending for re-download.
//
// Everything is synthetic: the fake device binds 127.0.0.1 on port 0, frames
// are built in memory, and every disk path lives under a temporary app root.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_digest.dart';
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

Map<String, Object?> _readJournalJson() {
  final decoded = jsonDecode(_journalFile().readAsStringSync());
  return Map<String, Object?>.from(decoded as Map);
}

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

WifiExportService _service({
  WifiExportJournalStore? journal,
  String? deviceId,
}) {
  final service = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    journal: journal,
    fileDoneGrace: Duration.zero,
  );
  service.deviceId = deviceId;
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_publish_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'the content digest matches the in-memory digest for empty, one-byte and '
    'chunk-spanning payloads',
    () async {
      final dir = await Directory.systemTemp.createTemp('wifi_digest_adv_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });

      Future<String> fileDigest(String name, List<int> bytes) async {
        final file = File(p.join(dir.path, name));
        await file.writeAsBytes(bytes, flush: true);
        return wifiExportContentDigest(file);
      }

      final empty = await fileDigest('empty.bin', const <int>[]);
      expect(empty, matches(_hex32));
      expect(empty, wifiExportContentDigestOfBytes(const <int>[]));

      final oneZero = await fileDigest('zero.bin', const <int>[0]);
      final oneOne = await fileDigest('one.bin', const <int>[1]);
      expect(oneZero, matches(_hex32));
      expect(oneZero, wifiExportContentDigestOfBytes(const <int>[0]));
      expect(oneOne, wifiExportContentDigestOfBytes(const <int>[1]));
      expect(oneZero, isNot(oneOne));
      expect(oneZero, isNot(empty), reason: 'length is mixed into the digest');

      final big = List<int>.generate(
        64 * 1024 + 17,
        (i) => (i * 31 + (i >> 9)) & 0xff,
      );
      final bigDigest = await fileDigest('big.bin', big);
      expect(bigDigest, matches(_hex32));
      expect(bigDigest, wifiExportContentDigestOfBytes(big));
      final changed = List<int>.of(big);
      changed[64 * 1024 + 3] ^= 0x01;
      final changedDigest = await fileDigest('big_changed.bin', changed);
      expect(changedDigest, isNot(bigDigest));
      expect(changedDigest, wifiExportContentDigestOfBytes(changed));
    },
  );

  test(
    'a written item is promoted only when the target digest matches and the '
    'pre-rename stat no longer describes it',
    () async {
      const fileId = 1718300301;
      final out = _root.exportsDir..createSync(recursive: true);
      final target = File(p.join(out.path, '$fileId.opus'));
      final payload = List<int>.generate(160, (i) => (i + 3) & 0xff);
      final digest = wifiExportContentDigestOfBytes(payload);
      final written = WifiExportPlanItem(
        fileId: fileId,
        payloadBytes: 160,
        committedBytes: 160,
        state: WifiExportItemState.written,
        contentDigest: digest,
        identity: 4,
        sourceVersion: 1,
      );

      // Target missing: nothing to promote.
      var reconciled = await reconcileWifiExportItem(written, out.path);
      expect(reconciled.publishState, WifiExportItemState.pending);
      expect(reconciled.isCommitted, isFalse);

      // Same length, different content: digest mismatch keeps it pending.
      await target.writeAsBytes(List<int>.filled(160, 0x11), flush: true);
      reconciled = await reconcileWifiExportItem(written, out.path);
      expect(reconciled.publishState, WifiExportItemState.pending);
      expect(reconciled.isCommitted, isFalse);

      // Identical content and no pre-rename stat: safe to promote.
      await target.writeAsBytes(payload, flush: true);
      reconciled = await reconcileWifiExportItem(written, out.path);
      expect(reconciled.publishState, WifiExportItemState.published);
      expect(reconciled.isCommitted, isTrue);
      expect(reconciled.committedBytes, 160);
      expect(reconciled.contentDigest, digest);

      // A written item whose target stat is unchanged from the pre-rename
      // snapshot (identical untouched bytes) is never promoted.
      final stat = target.statSync();
      final unchanged = WifiExportPlanItem(
        fileId: fileId,
        payloadBytes: 160,
        committedBytes: 160,
        state: WifiExportItemState.written,
        contentDigest: digest,
        targetModifiedUs: stat.modified.microsecondsSinceEpoch,
        targetChangedUs: stat.changed.microsecondsSinceEpoch,
      );
      final kept = await reconcileWifiExportItem(unchanged, out.path);
      expect(kept.publishState, WifiExportItemState.pending);
      expect(kept.isCommitted, isFalse);

      // Once the stat differs (the rename really happened), the same record is
      // promoted to published.
      final moved = WifiExportPlanItem(
        fileId: fileId,
        payloadBytes: 160,
        committedBytes: 160,
        state: WifiExportItemState.written,
        contentDigest: digest,
        targetModifiedUs: stat.modified.microsecondsSinceEpoch - 5000,
        targetChangedUs: stat.changed.microsecondsSinceEpoch - 5000,
      );
      final promoted = await reconcileWifiExportItem(moved, out.path);
      expect(promoted.publishState, WifiExportItemState.published);
      expect(promoted.isCommitted, isTrue);
    },
  );

  test(
    'a two-item batch cancelled during the second item\'s written journal '
    'write recovers the first item committed and the second pending',
    () async {
      const first = 1718300401;
      const second = 1718300402;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) => _serveFrames(session, id, 1),
      );
      addTearDown(device.close);
      // Write call order: 1 seed, 2 written(item1), 3 published(item1),
      // 4 written(item2).
      final store = _ProbeJournalStore(gateWriteCall: 4);
      final service = _service(journal: store, deviceId: 'device-A');
      addTearDown(service.dispose);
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
      expect(store.writeCalls, 4);
      expect(device.requestedFileIds, [first, second]);
      expect(
        File(firstPath).existsSync(),
        isTrue,
        reason: 'item 1 was published before item 2 reached its written write',
      );

      // Cancel while the second item's written record is mid-write.
      await service.cancel();
      store.unblock();
      await transfer.timeout(const Duration(seconds: 5)).catchError((_) => const <String>[]);

      expect(
        File(secondPath).existsSync(),
        isFalse,
        reason: 'the cancelled second item is never published',
      );
      expect(
        File('$secondPath.part').existsSync(),
        isFalse,
        reason: 'the cancelled attempt removes only its own .part',
      );

      // The journal left behind records item 1 as published and item 2 as
      // written (the in-flight write completed even though the session ended).
      final raw = _readJournalJson();
      expect(raw['deviceId'], 'device-A');
      final rawItems = [
        for (final item in raw['items'] as List)
          Map<String, Object?>.from(item as Map),
      ];
      final firstRow = rawItems.firstWhere((i) => i['fileId'] == first);
      final secondRow = rawItems.firstWhere((i) => i['fileId'] == second);
      expect(firstRow['state'], 'published');
      expect(secondRow['state'], 'written');

      // A fresh service on the same device recovers the batch: item 1 stays
      // committed, item 2 is pending for re-download.
      final reloaded = _service(
        journal: _ProbeJournalStore(),
        deviceId: 'device-A',
      );
      addTearDown(reloaded.dispose);
      final plan = await reloaded.pendingBatch();
      expect(plan, isNotNull);
      expect(plan!.items, hasLength(2));
      final firstItem = plan.items.firstWhere((i) => i.fileId == first);
      final secondItem = plan.items.firstWhere((i) => i.fileId == second);
      expect(
        firstItem.isCommitted,
        isTrue,
        reason: 'the published first item stays committed across recovery',
      );
      expect(firstItem.publishState, WifiExportItemState.published);
      expect(firstItem.contentDigest, matches(_hex32));
      expect(secondItem.isCommitted, isFalse);
      expect(secondItem.publishState, WifiExportItemState.pending);
      expect(
        secondItem.committedBytes,
        isNull,
        reason: 'a written item whose target is missing recovers as pending',
      );
      expect(plan.remainingCount, 1);
      expect(plan.deviceId, 'device-A');
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

/// Journal store that records every write attempt and can gate one write
/// before it reaches disk.
class _ProbeJournalStore extends WifiExportJournalStore {
  _ProbeJournalStore({this.gateWriteCall});

  final int? gateWriteCall;

  final Completer<void> gateEntered = Completer<void>();
  final Completer<void> gateRelease = Completer<void>();

  int writeCalls = 0;

  void unblock() {
    if (!gateRelease.isCompleted) gateRelease.complete();
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    if (gateWriteCall == call) {
      if (!gateEntered.isCompleted) gateEntered.complete();
      await gateRelease.future;
    }
    await super.write(plan);
  }
}
