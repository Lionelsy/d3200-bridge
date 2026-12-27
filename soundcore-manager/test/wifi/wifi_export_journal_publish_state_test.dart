// Wi-Fi resume journal publish states: temp-written vs formally published.
//
// A journal item must distinguish "the temp file was fully written" from
// "the target was published". Recovery may only treat an item as committed
// when the on-disk target provably matches what this run wrote, and a plan
// bound to one device must not be resumed by another. These tests also pin
// the content digest helper, the reconciliation matrix and the collision
// rules for recorded exports.
//
// All synthetic: temporary app root, loopback devices on port 0, no real
// recorder or fixed port.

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

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

const String _digest = '0123456789abcdef0123456789abcdef';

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

List<int> _frameBytes(int fill) => <int>[0xbc, ...List<int>.filled(159, fill)];

List<int> _expectedPayload(int frames, {List<int>? fills}) => <int>[
  for (var seq = 0; seq < frames; seq++)
    ..._frameBytes(fills == null ? seq + 1 : fills[seq]),
];

OfflineFileEntry _entry(int fileId, int frames) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

({int modifiedUs, int changedUs}) _statOf(String path) {
  final stat = FileStat.statSync(path);
  return (
    modifiedUs: stat.modified.microsecondsSinceEpoch,
    changedUs: stat.changed.microsecondsSinceEpoch,
  );
}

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

class _RecordingJournalStore extends WifiExportJournalStore {
  final List<WifiExportPlan> writes = <WifiExportPlan>[];
  int clearCalls = 0;

  @override
  Future<void> write(WifiExportPlan plan) async {
    writes.add(plan);
    await super.write(plan);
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
    _root = await installAppTestRoot('anker_wifi_publish_state_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test('legacy items keep the exact two-key and three-key JSON shapes and length-only commit state', () {
    const id = 1718200001;
    const pending = WifiExportPlanItem(fileId: id, payloadBytes: 320);
    expect(pending.state, isNull);
    expect(pending.publishState, WifiExportItemState.pending);
    expect(pending.committedBytes, isNull);
    expect(pending.isCommitted, isFalse);
    expect(pending.toJson(), {'fileId': id, 'payloadBytes': 320});
    final entry = pending.entry;
    expect(entry.fileId, id);
    expect(
      entry.sizeBytes,
      320 ~/
          OfflineFileEntry.payloadBytesPerFrame *
          OfflineFileEntry.listUnitsPerFrame,
    );

    final committed = pending.committed(320);
    expect(committed.state, isNull);
    expect(committed.publishState, WifiExportItemState.legacyPublished);
    expect(committed.committedBytes, 320);
    expect(committed.isCommitted, isTrue);
    expect(committed.toJson(), {
      'fileId': id,
      'payloadBytes': 320,
      'committedBytes': 320,
    });
    final partial = pending.committed(160);
    expect(partial.isCommitted, isFalse);
    expect(partial.publishState, WifiExportItemState.legacyPublished);

    final cleared = committed.withCommitted(null);
    expect(cleared.state, isNull);
    expect(cleared.committedBytes, isNull);
    expect(cleared.toJson(), {'fileId': id, 'payloadBytes': 320});
    final rewritten = pending.withCommitted(160);
    expect(rewritten.state, isNull);
    expect(rewritten.committedBytes, 160);
    expect(rewritten.toJson(), {
      'fileId': id,
      'payloadBytes': 320,
      'committedBytes': 160,
    });

    final roundTrip = WifiExportPlanItem.fromJson(committed.toJson());
    expect(roundTrip, isNotNull);
    expect(roundTrip!.state, isNull);
    expect(roundTrip.committedBytes, 320);
    expect(roundTrip.isCommitted, isTrue);
    expect(WifiExportPlanItem.fromJson(pending.toJson())!.isCommitted, isFalse);
  });

  test('written and published items serialize their state, digest and provenance binding', () {
    const id = 1718200002;
    const base = WifiExportPlanItem(fileId: id, payloadBytes: 160);

    final written = base.withWritten(
      bytes: 160,
      contentDigest: _digest,
      targetModifiedUs: 111,
      targetChangedUs: 222,
    );
    expect(written.state, WifiExportItemState.written);
    expect(written.publishState, WifiExportItemState.written);
    expect(
      written.isCommitted,
      isFalse,
      reason: 'a written temp is never committed, even at the full length',
    );
    expect(written.committedBytes, 160);
    expect(written.contentDigest, _digest);
    expect(written.identity, isNull);
    expect(written.sourceVersion, isNull);
    expect(written.targetModifiedUs, 111);
    expect(written.targetChangedUs, 222);
    expect(written.toJson(), {
      'fileId': id,
      'payloadBytes': 160,
      'state': 'written',
      'committedBytes': 160,
      'contentDigest': _digest,
      'targetModifiedUs': 111,
      'targetChangedUs': 222,
    });

    final writtenNoStats = base.withWritten(bytes: 160, contentDigest: _digest);
    expect(writtenNoStats.targetModifiedUs, isNull);
    expect(writtenNoStats.targetChangedUs, isNull);
    expect(writtenNoStats.toJson(), {
      'fileId': id,
      'payloadBytes': 160,
      'state': 'written',
      'committedBytes': 160,
      'contentDigest': _digest,
    });

    final published = base.withPublished(
      bytes: 160,
      contentDigest: _digest,
      identity: 3,
      sourceVersion: 2,
      targetModifiedUs: 111,
      targetChangedUs: 222,
    );
    expect(published.state, WifiExportItemState.published);
    expect(published.publishState, WifiExportItemState.published);
    expect(published.isCommitted, isTrue);
    expect(published.committedBytes, 160);
    expect(published.identity, 3);
    expect(published.sourceVersion, 2);
    expect(published.contentDigest, _digest);
    expect(published.targetModifiedUs, 111);
    expect(published.targetChangedUs, 222);
    expect(published.toJson(), {
      'fileId': id,
      'payloadBytes': 160,
      'state': 'published',
      'committedBytes': 160,
      'contentDigest': _digest,
      'targetModifiedUs': 111,
      'targetChangedUs': 222,
      'identity': 3,
      'sourceVersion': 2,
    });

    final zeroIdentity = base.withPublished(
      bytes: 160,
      contentDigest: _digest,
      identity: 0,
      sourceVersion: 2,
    );
    expect(zeroIdentity.identity, isNull);
    expect(zeroIdentity.sourceVersion, isNull);
    expect(zeroIdentity.toJson().containsKey('identity'), isFalse);
    expect(zeroIdentity.toJson().containsKey('sourceVersion'), isFalse);
    final zeroVersion = base.withPublished(
      bytes: 160,
      contentDigest: _digest,
      identity: 2,
      sourceVersion: 0,
    );
    expect(zeroVersion.identity, isNull);
    expect(zeroVersion.sourceVersion, isNull);
    final omittedPair = base.withPublished(bytes: 160, contentDigest: _digest);
    expect(omittedPair.identity, isNull);
    expect(omittedPair.sourceVersion, isNull);
    expect(omittedPair.isCommitted, isTrue);

    final growOnly = base.withPublished(
      bytes: 320,
      contentDigest: _digest,
      identity: 1,
      sourceVersion: 1,
    );
    expect(growOnly.isCommitted, isFalse);
    expect(growOnly.publishState, WifiExportItemState.published);

    for (final item in <WifiExportPlanItem>[
      written,
      writtenNoStats,
      published,
      zeroIdentity,
      growOnly,
    ]) {
      final restored = WifiExportPlanItem.fromJson(item.toJson());
      expect(
        restored,
        isNotNull,
        reason: 'item must round-trip: ${item.toJson()}',
      );
      expect(restored!.toJson(), item.toJson());
    }
  });

  test('a single supplied target stat is normalized to neither on written and published items', () {
    const id = 1718200050;
    const base = WifiExportPlanItem(fileId: id, payloadBytes: 160);

    final writtenModifiedOnly = base.withWritten(
      bytes: 160,
      contentDigest: _digest,
      targetModifiedUs: 111,
    );
    expect(writtenModifiedOnly.state, WifiExportItemState.written);
    expect(writtenModifiedOnly.targetModifiedUs, isNull);
    expect(writtenModifiedOnly.targetChangedUs, isNull);
    expect(writtenModifiedOnly.toJson(), {
      'fileId': id,
      'payloadBytes': 160,
      'state': 'written',
      'committedBytes': 160,
      'contentDigest': _digest,
    });

    final writtenChangedOnly = base.withWritten(
      bytes: 160,
      contentDigest: _digest,
      targetChangedUs: 222,
    );
    expect(writtenChangedOnly.targetModifiedUs, isNull);
    expect(writtenChangedOnly.targetChangedUs, isNull);
    expect(writtenChangedOnly.toJson(), writtenModifiedOnly.toJson());

    final publishedModifiedOnly = base.withPublished(
      bytes: 160,
      contentDigest: _digest,
      identity: 5,
      sourceVersion: 3,
      targetModifiedUs: 111,
    );
    expect(publishedModifiedOnly.state, WifiExportItemState.published);
    expect(publishedModifiedOnly.identity, 5);
    expect(publishedModifiedOnly.sourceVersion, 3);
    expect(publishedModifiedOnly.targetModifiedUs, isNull);
    expect(publishedModifiedOnly.targetChangedUs, isNull);
    expect(publishedModifiedOnly.toJson(), {
      'fileId': id,
      'payloadBytes': 160,
      'state': 'published',
      'committedBytes': 160,
      'contentDigest': _digest,
      'identity': 5,
      'sourceVersion': 3,
    });

    final publishedChangedOnly = base.withPublished(
      bytes: 160,
      contentDigest: _digest,
      identity: 5,
      sourceVersion: 3,
      targetChangedUs: 222,
    );
    expect(publishedChangedOnly.targetModifiedUs, isNull);
    expect(publishedChangedOnly.targetChangedUs, isNull);
    expect(publishedChangedOnly.toJson(), publishedModifiedOnly.toJson());

    // The same normalization applies through the plan mutators.
    final plan = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      deviceId: 'device-A',
      items: const [WifiExportPlanItem(fileId: id, payloadBytes: 160)],
    );
    final planWritten = plan.withWritten(
      id,
      bytes: 160,
      contentDigest: _digest,
      targetModifiedUs: 7,
    );
    expect(planWritten.items.single.targetModifiedUs, isNull);
    expect(planWritten.items.single.targetChangedUs, isNull);
    expect(planWritten.items.single.toJson(), writtenModifiedOnly.toJson());
    final planPublished = plan.withPublished(
      id,
      bytes: 160,
      contentDigest: _digest,
      identity: 5,
      sourceVersion: 3,
      targetChangedUs: 8,
    );
    expect(planPublished.items.single.targetModifiedUs, isNull);
    expect(planPublished.items.single.targetChangedUs, isNull);
    expect(planPublished.items.single.toJson(), publishedModifiedOnly.toJson());

    // Supplying both stats keeps both.
    final both = base.withWritten(
      bytes: 160,
      contentDigest: _digest,
      targetModifiedUs: 111,
      targetChangedUs: 222,
    );
    expect(both.targetModifiedUs, 111);
    expect(both.targetChangedUs, 222);
  });

  test('journal store round-trips device-bound plans and omits deviceId when unbound', () async {
    const id = 1718200003;
    const pendingItem = WifiExportPlanItem(fileId: id, payloadBytes: 160);
    final writtenItem =
        const WifiExportPlanItem(fileId: id + 1, payloadBytes: 160).withWritten(
          bytes: 160,
          contentDigest: _digest,
          targetModifiedUs: 7,
          targetChangedUs: 8,
        );
    final publishedItem =
        const WifiExportPlanItem(
          fileId: id + 2,
          payloadBytes: 160,
        ).withPublished(
          bytes: 160,
          contentDigest: _digest,
          identity: 4,
          sourceVersion: 2,
          targetModifiedUs: 7,
          targetChangedUs: 8,
        );
    final plan = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      deviceId: 'device-A',
      items: [pendingItem, writtenItem, publishedItem],
    );
    final planJson = plan.toJson();
    expect(planJson.keys.toSet(), {'targetDir', 'items', 'deviceId'},
        reason: 'the plan JSON is exactly targetDir, items and a non-null deviceId');
    expect(planJson['targetDir'], _root.exportsDir.path);
    expect(planJson['deviceId'], 'device-A');
    expect(planJson['items'], [
      pendingItem.toJson(),
      writtenItem.toJson(),
      publishedItem.toJson(),
    ]);

    await WifiExportJournalStore().write(plan);
    final raw = Map<String, Object?>.from(
      jsonDecode(await _journalFile().readAsString()) as Map,
    );
    expect(raw.keys.toSet(), {
      'version',
      'updatedAt',
      'targetDir',
      'items',
      'deviceId',
    });
    expect(raw['version'], WifiExportJournalStore.schemaVersion);
    expect(raw['updatedAt'], isA<String>());
    expect(raw['targetDir'], planJson['targetDir']);
    expect(raw['items'], planJson['items']);
    expect(raw['deviceId'], 'device-A');
    final rawItems = (raw['items'] as List)
        .map((item) => Map<String, Object?>.from(item as Map))
        .toList();
    expect(rawItems[0], {'fileId': id, 'payloadBytes': 160});
    expect(rawItems[1], {
      'fileId': id + 1,
      'payloadBytes': 160,
      'state': 'written',
      'committedBytes': 160,
      'contentDigest': _digest,
      'targetModifiedUs': 7,
      'targetChangedUs': 8,
    });
    expect(rawItems[2], {
      'fileId': id + 2,
      'payloadBytes': 160,
      'state': 'published',
      'committedBytes': 160,
      'contentDigest': _digest,
      'targetModifiedUs': 7,
      'targetChangedUs': 8,
      'identity': 4,
      'sourceVersion': 2,
    });

    final loaded = await WifiExportJournalStore().load();
    expect(loaded, isNotNull);
    expect(loaded!.deviceId, 'device-A');
    expect(loaded.items.map((i) => i.publishState).toList(), [
      WifiExportItemState.pending,
      WifiExportItemState.written,
      WifiExportItemState.published,
    ]);
    expect(loaded.items.map((i) => i.isCommitted).toList(), [
      false,
      false,
      true,
    ]);
    expect(loaded.items[1].contentDigest, _digest);
    expect(loaded.items[2].identity, 4);
    expect(loaded.items[2].sourceVersion, 2);

    final rewritten = plan.withWritten(
      id,
      bytes: 160,
      contentDigest: _digest,
      targetModifiedUs: 1,
      targetChangedUs: 2,
    );
    expect(rewritten.targetDir, plan.targetDir);
    expect(rewritten.deviceId, 'device-A');
    expect(rewritten.items.map((i) => i.fileId).toList(), [id, id + 1, id + 2]);
    expect(rewritten.items[0].publishState, WifiExportItemState.written);
    expect(rewritten.items[1].publishState, WifiExportItemState.written);

    final published = plan.withPublished(
      id,
      bytes: 160,
      contentDigest: _digest,
      identity: 5,
      sourceVersion: 1,
    );
    expect(published.targetDir, plan.targetDir);
    expect(published.deviceId, 'device-A');
    expect(published.items[0].publishState, WifiExportItemState.published);
    expect(published.items[0].identity, 5);
    expect(published.items[0].sourceVersion, 1);

    final commit = plan.withCommitted(id, 160);
    expect(commit.targetDir, plan.targetDir);
    expect(commit.deviceId, 'device-A');
    expect(commit.items[0].state, isNull);
    expect(commit.items[0].isCommitted, isTrue);
    expect(commit.items[1].publishState, WifiExportItemState.written);

    final unbound = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: [pendingItem],
    );
    final unboundJson = unbound.toJson();
    expect(unboundJson.keys.toSet(), {'targetDir', 'items'},
        reason: 'an unbound plan omits deviceId entirely');
    expect(unboundJson.containsKey('deviceId'), isFalse);
    expect(unboundJson['targetDir'], _root.exportsDir.path);
    expect(unboundJson['items'], [pendingItem.toJson()]);
    expect(plan.toJson()['deviceId'], 'device-A');
    await WifiExportJournalStore().write(unbound);
    final rawUnbound = Map<String, Object?>.from(
      jsonDecode(await _journalFile().readAsString()) as Map,
    );
    expect(rawUnbound.keys.toSet(), {
      'version',
      'updatedAt',
      'targetDir',
      'items',
    });
    final loadedUnbound = await WifiExportJournalStore().load();
    expect(loadedUnbound, isNotNull);
    expect(loadedUnbound!.deviceId, isNull);
  });

  test(
    'journal validation rejects inconsistent publish state fields',
    () async {
      const base = <String, Object?>{'fileId': 1, 'payloadBytes': 160};
      Map<String, Object?> withFields(Map<String, Object?> extra) =>
          <String, Object?>{...base, ...extra};

      final valid = <Map<String, Object?>>[
        withFields({'state': 'pending'}),
        withFields({'committedBytes': 160}),
        withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
        }),
        withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetModifiedUs': 1,
          'targetChangedUs': 2,
        }),
        withFields({
          'state': 'written',
          'committedBytes': 320,
          'contentDigest': _digest,
        }),
        withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetModifiedUs': 1,
          'targetChangedUs': 2,
          'identity': 2,
          'sourceVersion': 1,
        }),
        withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
        }),
      ];
      for (final raw in valid) {
        expect(
          WifiExportPlanItem.fromJson(raw),
          isNotNull,
          reason: 'valid: $raw',
        );
      }

      final invalid = <String, Map<String, Object?>>{
        'pending with committedBytes': withFields({
          'state': 'pending',
          'committedBytes': 160,
        }),
        'pending with digest': withFields({
          'state': 'pending',
          'contentDigest': _digest,
        }),
        'pending with target stat': withFields({
          'state': 'pending',
          'targetModifiedUs': 1,
        }),
        'pending with identity': withFields({
          'state': 'pending',
          'identity': 2,
          'sourceVersion': 1,
        }),
        'unknown state': withFields({'state': 'done', 'committedBytes': 160}),
        'legacyPublished state': withFields({
          'state': 'legacyPublished',
          'committedBytes': 160,
        }),
        'non-string state': withFields({'state': 1, 'committedBytes': 160}),
        'written without digest': withFields({
          'state': 'written',
          'committedBytes': 160,
        }),
        'written short digest': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest.substring(0, 31),
        }),
        'written long digest': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': '${_digest}0',
        }),
        'written uppercase digest': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest.toUpperCase(),
        }),
        'written non-hex digest': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': 'z' * 32,
        }),
        'written without committedBytes': withFields({
          'state': 'written',
          'contentDigest': _digest,
        }),
        'written zero committedBytes': withFields({
          'state': 'written',
          'committedBytes': 0,
          'contentDigest': _digest,
        }),
        'written one target stat': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetModifiedUs': 1,
        }),
        'written only changed stat': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetChangedUs': 2,
        }),
        'written non-int target stat': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetModifiedUs': '1',
          'targetChangedUs': 2,
        }),
        'written with identity': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'identity': 2,
          'sourceVersion': 1,
        }),
        'written with sourceVersion only': withFields({
          'state': 'written',
          'committedBytes': 160,
          'contentDigest': _digest,
          'sourceVersion': 1,
        }),
        'published without digest': withFields({
          'state': 'published',
          'committedBytes': 160,
        }),
        'published without committedBytes': withFields({
          'state': 'published',
          'contentDigest': _digest,
        }),
        'published zero committedBytes': withFields({
          'state': 'published',
          'committedBytes': 0,
          'contentDigest': _digest,
        }),
        'published one target stat': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'targetModifiedUs': 1,
        }),
        'published only identity': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'identity': 2,
        }),
        'published only sourceVersion': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'sourceVersion': 1,
        }),
        'published zero identity': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'identity': 0,
          'sourceVersion': 1,
        }),
        'published zero sourceVersion': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': _digest,
          'identity': 1,
          'sourceVersion': 0,
        }),
        'published bad digest': withFields({
          'state': 'published',
          'committedBytes': 160,
          'contentDigest': 'not-a-digest',
        }),
        'legacy with digest': withFields({'contentDigest': _digest}),
        'legacy with identity': withFields({'identity': 2, 'sourceVersion': 1}),
        'legacy with target stat': withFields({
          'targetModifiedUs': 1,
          'targetChangedUs': 2,
        }),
      };
      for (final entry in invalid.entries) {
        expect(
          WifiExportPlanItem.fromJson(entry.value),
          isNull,
          reason: entry.key,
        );
      }

      // A grow-only written record round-trips but is never committed.
      final growOnly = WifiExportPlanItem.fromJson({
        'fileId': 9,
        'payloadBytes': 160,
        'state': 'written',
        'committedBytes': 320,
        'contentDigest': _digest,
      });
      expect(growOnly, isNotNull);
      expect(growOnly!.isCommitted, isFalse);
      expect(growOnly.publishState, WifiExportItemState.written);
      expect(growOnly.toJson(), {
        'fileId': 9,
        'payloadBytes': 160,
        'state': 'written',
        'committedBytes': 320,
        'contentDigest': _digest,
      });

      // A journal holding an invalid publish state is cleared as corrupt.
      await _journalFile().parent.create(recursive: true);
      await _journalFile().writeAsString(
        jsonEncode({
          'version': 1,
          'updatedAt': 'synthetic',
          'targetDir': _root.exportsDir.path,
          'items': [
            {
              'fileId': 1718200019,
              'payloadBytes': 160,
              'state': 'published',
              'committedBytes': 160,
              'contentDigest': _digest,
              'identity': 2,
            },
          ],
        }),
        flush: true,
      );
      expect(await WifiExportJournalStore().load(), isNull);
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test('content digest is a stable 32-hex fingerprint that changes with any byte or length', () async {
    expect(wifiExportContentDigestHexLength, 32);
    final bytes = List<int>.generate(160, (i) => i & 0xFF);
    final digest = wifiExportContentDigestOfBytes(bytes);
    expect(digest, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(digest.length, wifiExportContentDigestHexLength);
    expect(wifiExportContentDigestOfBytes(List<int>.of(bytes)), digest);

    final path = p.join(_root.root.path, 'digest', 'sample.bin');
    await _writeBytes(path, bytes);
    final fromFile = await wifiExportContentDigest(File(path));
    expect(fromFile, digest);
    expect(await wifiExportContentDigestOfPath(path), digest);

    for (final index in <int>[0, 80, 159]) {
      final changed = List<int>.of(bytes);
      changed[index] = changed[index] ^ 0xFF;
      expect(
        wifiExportContentDigestOfBytes(changed),
        isNot(digest),
        reason: 'single-byte change at $index',
      );
    }
    expect(wifiExportContentDigestOfBytes(<int>[...bytes, 0]), isNot(digest));
    expect(
      wifiExportContentDigestOfBytes(bytes.sublist(0, 159)),
      isNot(digest),
    );
    expect(
      wifiExportContentDigestOfBytes(_frameBytes(1)),
      isNot(wifiExportContentDigestOfBytes(_frameBytes(2))),
    );
  });

  test('reconcile keeps a published item committed only while its digest and length match', () async {
    final dir = Directory(p.join(_root.root.path, 'reconcile_published'));
    await dir.create(recursive: true);
    const payloadBytes = 160;
    const fileId = 1718200010;
    final bytes = List<int>.generate(160, (i) => (i * 5 + 1) & 0xFF);
    final targetPath = p.join(dir.path, '$fileId.opus');
    await _writeBytes(targetPath, bytes);
    final digest = wifiExportContentDigestOfBytes(bytes);
    final stat = _statOf(targetPath);
    final published = WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: payloadBytes,
      state: WifiExportItemState.published,
      committedBytes: payloadBytes,
      contentDigest: digest,
      identity: 2,
      sourceVersion: 1,
      targetModifiedUs: stat.modifiedUs,
      targetChangedUs: stat.changedUs,
    );

    final kept = await reconcileWifiExportItem(published, dir.path);
    expect(kept.publishState, WifiExportItemState.published);
    expect(kept.isCommitted, isTrue);
    expect(kept.committedBytes, payloadBytes);
    expect(kept.contentDigest, digest);
    expect(kept.identity, 2);
    expect(kept.sourceVersion, 1);
    expect(kept.targetModifiedUs, stat.modifiedUs);
    expect(kept.targetChangedUs, stat.changedUs);

    await _writeBytes(targetPath, List<int>.filled(80, 0x33));
    final short = await reconcileWifiExportItem(published, dir.path);
    expect(short.publishState, WifiExportItemState.pending);
    expect(short.isCommitted, isFalse);
    expect(short.committedBytes, isNull);
    expect(short.toJson(), {'fileId': fileId, 'payloadBytes': payloadBytes});

    await _writeBytes(targetPath, List<int>.filled(160, 0x33));
    final rewritten = await reconcileWifiExportItem(published, dir.path);
    expect(rewritten.publishState, WifiExportItemState.pending);
    expect(rewritten.isCommitted, isFalse);
    expect(rewritten.committedBytes, isNull);

    await File(targetPath).delete();
    final missing = await reconcileWifiExportItem(published, dir.path);
    expect(missing.publishState, WifiExportItemState.pending);
    expect(missing.committedBytes, isNull);

    final linkTarget = File(p.join(dir.path, 'open-link-target.bin'));
    await linkTarget.writeAsBytes(bytes, flush: true);
    await Link(targetPath).create(linkTarget.path);
    final linked = await reconcileWifiExportItem(published, dir.path);
    expect(linked.publishState, WifiExportItemState.pending);
    expect(linked.committedBytes, isNull);
  });

  test('reconcile promotes a written item only when the digest matches and the target stat changed or was absent', () async {
    final dir = Directory(p.join(_root.root.path, 'reconcile_written'));
    await dir.create(recursive: true);
    const payloadBytes = 160;
    const fileId = 1718200011;
    final bytes = List<int>.generate(160, (i) => (i * 11 + 7) & 0xFF);
    final targetPath = p.join(dir.path, '$fileId.opus');
    await _writeBytes(targetPath, bytes);
    final digest = wifiExportContentDigestOfBytes(bytes);
    final stat = _statOf(targetPath);
    const base = WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes);

    final absentStats = base.withWritten(
      bytes: payloadBytes,
      contentDigest: digest,
    );
    final promoted = await reconcileWifiExportItem(absentStats, dir.path);
    expect(promoted.publishState, WifiExportItemState.published);
    expect(promoted.isCommitted, isTrue);
    expect(promoted.committedBytes, payloadBytes);
    expect(promoted.contentDigest, digest);
    expect(promoted.targetModifiedUs, isNull);
    expect(promoted.targetChangedUs, isNull);
    expect(promoted.identity, isNull);
    expect(promoted.sourceVersion, isNull);

    final modifiedDifferently = base.withWritten(
      bytes: payloadBytes,
      contentDigest: digest,
      targetModifiedUs: stat.modifiedUs - 1000000,
      targetChangedUs: stat.changedUs,
    );
    final promotedByModified = await reconcileWifiExportItem(
      modifiedDifferently,
      dir.path,
    );
    expect(promotedByModified.publishState, WifiExportItemState.published);
    expect(promotedByModified.isCommitted, isTrue);
    expect(promotedByModified.targetModifiedUs, stat.modifiedUs - 1000000);
    expect(promotedByModified.targetChangedUs, stat.changedUs);

    final changedDifferently = base.withWritten(
      bytes: payloadBytes,
      contentDigest: digest,
      targetModifiedUs: stat.modifiedUs,
      targetChangedUs: stat.changedUs - 1000000,
    );
    final promotedByChanged = await reconcileWifiExportItem(
      changedDifferently,
      dir.path,
    );
    expect(promotedByChanged.publishState, WifiExportItemState.published);
    expect(promotedByChanged.isCommitted, isTrue);

    // Same stat as the pre-rename snapshot: an untouched, identical old file
    // is not proof that this run published it.
    final unchanged = base.withWritten(
      bytes: payloadBytes,
      contentDigest: digest,
      targetModifiedUs: stat.modifiedUs,
      targetChangedUs: stat.changedUs,
    );
    final keptPending = await reconcileWifiExportItem(unchanged, dir.path);
    expect(keptPending.publishState, WifiExportItemState.pending);
    expect(keptPending.isCommitted, isFalse);
    expect(keptPending.committedBytes, isNull);
    expect(keptPending.contentDigest, isNull);
    expect(keptPending.toJson(), {
      'fileId': fileId,
      'payloadBytes': payloadBytes,
    });

    final wrongDigest = base.withWritten(
      bytes: payloadBytes,
      contentDigest: wifiExportContentDigestOfBytes(
        List<int>.filled(160, 0x99),
      ),
      targetModifiedUs: stat.modifiedUs - 1000000,
      targetChangedUs: stat.changedUs - 1000000,
    );
    final mismatch = await reconcileWifiExportItem(wrongDigest, dir.path);
    expect(mismatch.publishState, WifiExportItemState.pending);

    await _writeBytes(targetPath, bytes.sublist(0, 159));
    final truncated = await reconcileWifiExportItem(absentStats, dir.path);
    expect(truncated.publishState, WifiExportItemState.pending);

    final growBytes = List<int>.generate(320, (i) => i & 0xFF);
    await _writeBytes(targetPath, growBytes);
    final growItem = base.withWritten(
      bytes: 320,
      contentDigest: wifiExportContentDigestOfBytes(growBytes),
    );
    final growResult = await reconcileWifiExportItem(growItem, dir.path);
    expect(growResult.publishState, WifiExportItemState.pending);
    expect(growResult.committedBytes, isNull);

    await File(targetPath).delete();
    final missing = await reconcileWifiExportItem(absentStats, dir.path);
    expect(missing.publishState, WifiExportItemState.pending);

    await Directory(targetPath).create();
    final directoryTarget = await reconcileWifiExportItem(
      absentStats,
      dir.path,
    );
    expect(directoryTarget.publishState, WifiExportItemState.pending);
    await Directory(targetPath).delete();

    final linkTarget = File(p.join(dir.path, 'written-link-target.bin'));
    await linkTarget.writeAsBytes(bytes, flush: true);
    await Link(targetPath).create(linkTarget.path);
    final linkedTarget = await reconcileWifiExportItem(absentStats, dir.path);
    expect(linkedTarget.publishState, WifiExportItemState.pending);
  });

  test('reconcile keeps legacy items committed by length and maps pending items back to pending', () async {
    final dir = Directory(p.join(_root.root.path, 'reconcile_legacy'));
    await dir.create(recursive: true);
    const fileId = 1718200012;
    final targetPath = p.join(dir.path, '$fileId.opus');
    await _writeBytes(targetPath, List<int>.filled(160, 0x44));
    const legacy = WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: 160,
      committedBytes: 160,
    );

    final kept = await reconcileWifiExportItem(legacy, dir.path);
    expect(kept.publishState, WifiExportItemState.legacyPublished);
    expect(kept.state, isNull);
    expect(kept.isCommitted, isTrue);
    expect(kept.committedBytes, 160);
    expect(kept.toJson(), {
      'fileId': fileId,
      'payloadBytes': 160,
      'committedBytes': 160,
    });

    const pendingItem = WifiExportPlanItem(fileId: fileId, payloadBytes: 160);
    final stillPending = await reconcileWifiExportItem(pendingItem, dir.path);
    expect(stillPending.publishState, WifiExportItemState.pending);
    expect(stillPending.committedBytes, isNull);

    await _writeBytes(targetPath, List<int>.filled(80, 0x44));
    final short = await reconcileWifiExportItem(legacy, dir.path);
    expect(short.publishState, WifiExportItemState.pending);
    expect(short.committedBytes, isNull);

    await File(targetPath).delete();
    final missing = await reconcileWifiExportItem(legacy, dir.path);
    expect(missing.publishState, WifiExportItemState.pending);
  });

  test('pendingBatch is bound to the journal device and refuses another device without clearing the journal', () async {
    const committedId = 1718200020;
    const pendingId = 1718200021;
    final bytes = List<int>.generate(160, (i) => (i * 3 + 2) & 0xFF);
    final path = _root.exportPath(committedId);
    await _writeBytes(path, bytes);
    final digest = wifiExportContentDigestOfBytes(bytes);
    final stat = _statOf(path);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: committedId,
            payloadBytes: 160,
            state: WifiExportItemState.published,
            committedBytes: 160,
            contentDigest: digest,
            identity: 3,
            sourceVersion: 2,
            targetModifiedUs: stat.modifiedUs,
            targetChangedUs: stat.changedUs,
          ),
          const WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
        ],
      ),
    );

    final other = _service(deviceId: 'device-B');
    addTearDown(other.dispose);
    expect(
      await other.pendingBatch(),
      isNull,
      reason: 'a batch bound to device-A must not resume on device-B',
    );
    expect(await _journalFile().exists(), isTrue);
    final unbound = _service();
    addTearDown(unbound.dispose);
    expect(
      await unbound.pendingBatch(),
      isNull,
      reason: 'a batch bound to device-A must not resume without a device',
    );
    expect(await _journalFile().exists(), isTrue);
    final loaded = await WifiExportJournalStore().load();
    expect(loaded, isNotNull);
    expect(loaded!.deviceId, 'device-A');
    expect(loaded.items, hasLength(2));

    final owner = _service(deviceId: 'device-A');
    addTearDown(owner.dispose);
    final pending = await owner.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.deviceId, 'device-A');
    expect(pending.remainingCount, 1);
    expect(pending.remainingItems.single.fileId, pendingId);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(pending.remainingItems.single.state, isNull);
    expect(pending.remainingItems.single.contentDigest, isNull);
    final committed = pending.items.firstWhere(
      (item) => item.fileId == committedId,
    );
    expect(committed.publishState, WifiExportItemState.published);
    expect(committed.isCommitted, isTrue);
    expect(committed.committedBytes, 160);
    expect(committed.contentDigest, digest);
    expect(committed.identity, 3);
    expect(committed.sourceVersion, 2);
    expect(pending.committedPaths, [path]);
    expect(await _journalFile().exists(), isTrue);
  });

  test('pendingBatch promotes a written item whose target matches the journaled digest', () async {
    const promotedId = 1718200022;
    const pendingId = 1718200023;
    final bytes = List<int>.generate(160, (i) => (i * 9 + 5) & 0xFF);
    final path = _root.exportPath(promotedId);
    await _writeBytes(path, bytes);
    final digest = wifiExportContentDigestOfBytes(bytes);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: promotedId,
            payloadBytes: 160,
            state: WifiExportItemState.written,
            committedBytes: 160,
            contentDigest: digest,
          ),
          const WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
        ],
      ),
    );

    final service = _service(deviceId: 'device-A');
    addTearDown(service.dispose);
    final pending = await service.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.fileId, pendingId);
    final promoted = pending.items.firstWhere(
      (item) => item.fileId == promotedId,
    );
    expect(promoted.publishState, WifiExportItemState.published);
    expect(promoted.isCommitted, isTrue);
    expect(promoted.committedBytes, 160);
    expect(promoted.contentDigest, digest);
    expect(promoted.targetModifiedUs, isNull);
    expect(promoted.targetChangedUs, isNull);
    expect(pending.committedPaths, [path]);
    expect(await _journalFile().exists(), isTrue);
  });

  test('pendingBatch clears the journal when every written item resolves to published', () async {
    const fileId = 1718200024;
    final bytes = List<int>.generate(160, (i) => (i * 13 + 1) & 0xFF);
    final path = _root.exportPath(fileId);
    await _writeBytes(path, bytes);
    final digest = wifiExportContentDigestOfBytes(bytes);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            state: WifiExportItemState.written,
            committedBytes: 160,
            contentDigest: digest,
          ),
        ],
      ),
    );

    final service = _service(deviceId: 'device-A');
    addTearDown(service.dispose);
    expect(await service.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
  });

  test('pendingBatch keeps legacy items length-only when the journal has no device', () async {
    const committedId = 1718200025;
    const pendingId = 1718200026;
    final path = _root.exportPath(committedId);
    await _writeBytes(path, List<int>.filled(160, 0x6b));
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: const [
          WifiExportPlanItem(
            fileId: committedId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
          WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
        ],
      ),
    );

    final service = _service();
    addTearDown(service.dispose);
    final pending = await service.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.deviceId, isNull);
    expect(pending.remainingCount, 1);
    expect(pending.remainingItems.single.fileId, pendingId);
    final committed = pending.items.firstWhere(
      (item) => item.fileId == committedId,
    );
    expect(committed.state, isNull);
    expect(committed.publishState, WifiExportItemState.legacyPublished);
    expect(committed.isCommitted, isTrue);
    expect(committed.committedBytes, 160);
    expect(await _journalFile().exists(), isTrue);
  });

  test('pendingBatch reconciles legacy commits to pending once the service is bound to a device', () async {
    const committedId = 1718200027;
    const pendingId = 1718200028;
    final path = _root.exportPath(committedId);
    await _writeBytes(path, List<int>.filled(160, 0x6c));
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: const [
          WifiExportPlanItem(
            fileId: committedId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
          WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
        ],
      ),
    );
    final journalBefore = await _journalFile().readAsBytes();

    final bound = _service(deviceId: 'device-A');
    addTearDown(bound.dispose);
    final pending = await bound.pendingBatch();
    expect(
      pending,
      isNotNull,
      reason:
          'a legacy journal is resumable once a device is known, but its '
          'legacy commits cannot prove which device produced the file',
    );
    expect(
      pending!.remainingCount,
      2,
      reason:
          'a length-only legacy commit is reconciled to pending for a bound '
          'device',
    );
    for (final item in pending.items) {
      expect(item.publishState, WifiExportItemState.pending);
      expect(item.isCommitted, isFalse);
      expect(item.committedBytes, isNull);
      expect(item.contentDigest, isNull);
      expect(item.state, isNull);
    }
    expect(pending.committedPaths, isEmpty);
    expect(await _journalFile().exists(), isTrue,
        reason: 'the journal stays for a re-download');
    expect(await _journalFile().readAsBytes(), journalBefore,
        reason: 'a non-empty pending plan is returned without rewriting the journal');

    final unbound = _service();
    addTearDown(unbound.dispose);
    final legacy = await unbound.pendingBatch();
    expect(legacy, isNotNull);
    expect(legacy!.deviceId, isNull);
    expect(
      legacy.remainingCount,
      1,
      reason: 'with no device the legacy length-only rule is unchanged',
    );
    final committed = legacy.items.firstWhere(
      (item) => item.fileId == committedId,
    );
    expect(committed.state, isNull);
    expect(committed.publishState, WifiExportItemState.legacyPublished);
    expect(committed.isCommitted, isTrue);
    expect(committed.committedBytes, 160);
    final stillPending = legacy.items.firstWhere(
      (item) => item.fileId == pendingId,
    );
    expect(stillPending.publishState, WifiExportItemState.pending);
    expect(stillPending.committedBytes, isNull);
  });

  test('a legacy journal without a device is not reused once the batch is bound to a device', () async {
    const fileId = 1718200030;
    final path = _root.exportPath(fileId);
    final oldBytes = List<int>.filled(160, 0x77);
    await _writeBytes(path, oldBytes);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: const [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
        ],
      ),
    );
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _RecordingJournalStore();
    final service = _service(journal: store, deviceId: 'device-A');
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(
      device.requestedFileIds,
      [fileId],
      reason: 'a legacy unbound commit must not skip the download for a bound device',
    );
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    expect(
      await _preservedCopyOf(oldBytes),
      isNotNull,
      reason: 'the old file bytes are preserved when the new download replaces them',
    );
    expect(store.writes, isNotEmpty);
    final seed = store.writes.first;
    expect(seed.deviceId, 'device-A');
    expect(seed.items.single.fileId, fileId);
    expect(seed.items.single.isCommitted, isFalse);
    expect(seed.items.single.committedBytes, isNull);
    expect(seed.items.single.state, isNull);
    expect(await _journalFile().exists(), isFalse);
  });

  test('a published item for the same device is reused with its digest and identity and only pending files are downloaded', () async {
    const committedId = 1718200031;
    const pendingId = 1718200032;
    final committedPath = _root.exportPath(committedId);
    final pendingPath = _root.exportPath(pendingId);
    final committedBytes = List<int>.generate(160, (i) => (i * 17 + 3) & 0xFF);
    await _writeBytes(committedPath, committedBytes);
    final digest = wifiExportContentDigestOfBytes(committedBytes);
    final stat = _statOf(committedPath);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: committedId,
            payloadBytes: 160,
            state: WifiExportItemState.published,
            committedBytes: 160,
            contentDigest: digest,
            identity: 3,
            sourceVersion: 2,
            targetModifiedUs: stat.modifiedUs,
            targetChangedUs: stat.changedUs,
          ),
          const WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
        ],
      ),
    );
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _RecordingJournalStore();
    final service = _service(journal: store, deviceId: 'device-A');
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(committedId, 1), _entry(pendingId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(device.requestedFileIds, [pendingId]);
    expect(saved, [committedPath, pendingPath]);
    expect(await File(committedPath).readAsBytes(), committedBytes);
    expect(await File(pendingPath).readAsBytes(), _expectedPayload(1));
    expect(store.writes, isNotEmpty);
    final seed = store.writes.first;
    expect(seed.deviceId, 'device-A');
    final reused = seed.items.firstWhere((item) => item.fileId == committedId);
    expect(reused.publishState, WifiExportItemState.published);
    expect(reused.isCommitted, isTrue);
    expect(reused.committedBytes, 160);
    expect(reused.contentDigest, digest);
    expect(reused.identity, 3);
    expect(reused.sourceVersion, 2);
    final pending = seed.items.firstWhere((item) => item.fileId == pendingId);
    expect(pending.isCommitted, isFalse);
    expect(pending.committedBytes, isNull);
    expect(pending.state, isNull);
    expect(await _journalFile().exists(), isFalse);
  });

  test('a written item that is not provably published is rebuilt as pending when a new batch starts', () async {
    const fileId = 1718200033;
    final path = _root.exportPath(fileId);
    final oldBytes = List<int>.filled(160, 0x33);
    await _writeBytes(path, oldBytes);
    final oldDigest = wifiExportContentDigestOfBytes(oldBytes);
    final stat = _statOf(path);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            state: WifiExportItemState.written,
            committedBytes: 160,
            contentDigest: oldDigest,
            targetModifiedUs: stat.modifiedUs,
            targetChangedUs: stat.changedUs,
          ),
        ],
      ),
    );
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final store = _RecordingJournalStore();
    final service = _service(journal: store, deviceId: 'device-A');
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(device.requestedFileIds, [fileId]);
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    expect(await _preservedCopyOf(oldBytes), isNotNull);
    expect(store.writes, isNotEmpty);
    final seed = store.writes.first;
    expect(seed.deviceId, 'device-A');
    final item = seed.items.single;
    expect(item.isCommitted, isFalse);
    expect(item.committedBytes, isNull);
    expect(item.state, isNull);
    expect(item.contentDigest, isNull);
    expect(item.toJson(), {'fileId': fileId, 'payloadBytes': 160});
    expect(await _journalFile().exists(), isFalse);
  });

  test(
    'a cancelled same-length recovery stays bound to the exporting device',
    () async {
      const fileId = 1718200034;
      final path = _root.exportPath(fileId);
      final oldBytes = List<int>.filled(160, 0x77);
      await _writeBytes(path, oldBytes);
      final device = await _deviceFor(frames: 1);
      addTearDown(device.close);
      final store = _GateJournalStore(gateWriteCall: 2);
      final service = _service(journal: store, deviceId: 'device-A');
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
      final cancelFuture = service.cancel();
      store.writeRelease.complete();
      final saved = await transfer.timeout(const Duration(seconds: 8));
      await cancelFuture.timeout(const Duration(seconds: 2));

      expect(saved, isEmpty);
      expect(await File(path).readAsBytes(), oldBytes);
      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.deviceId, 'device-A');
      expect(reloaded.items.single.publishState, WifiExportItemState.written);
      expect(reloaded.items.single.committedBytes, 160);

      final other = _service(deviceId: 'device-B');
      addTearDown(other.dispose);
      expect(await other.pendingBatch(), isNull);
      expect(await _journalFile().exists(), isTrue);

      final owner = _service(deviceId: 'device-A');
      addTearDown(owner.dispose);
      final pending = await owner.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.deviceId, 'device-A');
      expect(pending.remainingCount, 1);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
    },
  );

  test('a rename failure after the written record keeps the old file and the pending item, and a retry succeeds', () async {
    const fileId = 1718200035;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    final oldBytes = List<int>.filled(160, 0x77);
    await _writeBytes(path, oldBytes);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final publisher = LocalExportPublisher(
      index: index,
      beforeCommitSeam: () {
        // The staged file vanishes after the publisher pre-verified it but
        // before the final rename can run.
        final staged = File(partPath);
        if (staged.existsSync()) staged.deleteSync();
      },
    );
    final service = _service(publisher: publisher);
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
    expect(await File(path).readAsBytes(), oldBytes);
    expect(await File(partPath).exists(), isFalse);
    expect(await _quarantineFiles(), isEmpty);
    final reloaded = await WifiExportJournalStore().load();
    expect(reloaded, isNotNull);
    expect(reloaded!.items.single.publishState, WifiExportItemState.written);

    final probe = _service();
    addTearDown(probe.dispose);
    final pending = await probe.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingCount, 1);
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
  });

  test('a strict-prefix re-export from the same device repairs the fragment and advances the source version', () async {
    const fileId = 1718200040;
    final path = _root.exportPath(fileId);
    var frames = 1;
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) => _serveFrames(session, id, frames),
    );
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final service = _collisionService(index, deviceId: 'device-A');
    addTearDown(service.dispose);

    final firstSaved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(firstSaved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(1));
    final first = index.recordFor(path);
    expect(
      first,
      isNotNull,
      reason: 'a verified publish must record provenance',
    );
    expect(first!.identity, greaterThanOrEqualTo(1));
    expect(first.sourceVersion, 1);
    expect(first.sourceBytes, 160);
    expect(first.bytes, 160);
    expect(first.deviceId, 'device-A');
    expect(first.origin, ExportOrigin.wifi);
    expect(first.role, ExportFileRole.opus);

    frames = 2;
    final secondSaved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 2)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(secondSaved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(2));
    expect(
      await _quarantineFiles(),
      isEmpty,
      reason: 'a same-device prefix repair does not preserve the old fragment',
    );
    final second = index.recordFor(path);
    expect(second, isNotNull);
    expect(second!.identity, first.identity);
    expect(second.sourceVersion, 2);
    expect(second.sourceBytes, 320);
    expect(second.bytes, 320);
    expect(second.deviceId, 'device-A');
    expect(await _journalFile().exists(), isFalse);
  });

  test('a strict-prefix re-export from another device preserves the old fragment under a new identity', () async {
    const fileId = 1718200041;
    final path = _root.exportPath(fileId);
    var frames = 1;
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) => _serveFrames(session, id, frames),
    );
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final service = _collisionService(index, deviceId: 'device-A');
    addTearDown(service.dispose);

    await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    final first = index.recordFor(path);
    expect(first, isNotNull);
    final fragmentBytes = _expectedPayload(1);
    expect(await File(path).readAsBytes(), fragmentBytes);

    service.deviceId = 'device-B';
    frames = 2;
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 2)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), _expectedPayload(2));
    final preserved = await _preservedCopyOf(fragmentBytes);
    expect(
      preserved,
      isNotNull,
      reason: 'a fragment recorded for another device is not repaired in place',
    );
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    final second = index.recordFor(path);
    expect(second, isNotNull);
    expect(second!.identity, greaterThan(first!.identity));
    expect(second.sourceVersion, 1);
    expect(second.sourceBytes, 320);
    expect(second.bytes, 320);
    expect(second.deviceId, 'device-B');
  });

  test('a different-content re-export from the same device preserves the old file under a new identity', () async {
    const fileId = 1718200042;
    final path = _root.exportPath(fileId);
    var fill = 1;
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) => _serveFrames(session, id, 1, fills: [fill]),
    );
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final service = _collisionService(index, deviceId: 'device-A');
    addTearDown(service.dispose);

    await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    final first = index.recordFor(path);
    expect(first, isNotNull);
    final oldBytes = _expectedPayload(1, fills: [1]);
    expect(await File(path).readAsBytes(), oldBytes);

    fill = 9;
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    final newBytes = _expectedPayload(1, fills: [9]);
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), newBytes);
    final preserved = await _preservedCopyOf(oldBytes);
    expect(
      preserved,
      isNotNull,
      reason: 'different content from the same device is not a fragment repair',
    );
    expect(
      p.basename(preserved!.path),
      matches(RegExp('^$fileId\\.quarantined-legacy-\\d+\\.opus\$')),
    );
    final second = index.recordFor(path);
    expect(second, isNotNull);
    expect(second!.identity, greaterThan(first!.identity));
    expect(second.sourceVersion, 1);
    expect(second.sourceBytes, 160);
    expect(second.deviceId, 'device-A');
  });

  test('an identical re-export from the same device keeps its identity and version without quarantine', () async {
    const fileId = 1718200043;
    final path = _root.exportPath(fileId);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final service = _collisionService(index, deviceId: 'device-A');
    addTearDown(service.dispose);
    final bytes = _expectedPayload(1);

    final firstSaved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(firstSaved, [path]);
    final first = index.recordFor(path);
    expect(first, isNotNull);
    expect(first!.identity, greaterThanOrEqualTo(1));

    final secondSaved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(secondSaved, [path]);
    expect(await File(path).readAsBytes(), bytes);
    expect(await _quarantineFiles(), isEmpty);
    final second = index.recordFor(path);
    expect(second, isNotNull);
    expect(second!.identity, first.identity);
    expect(second.sourceVersion, first.sourceVersion);
    expect(second.sourceVersion, 1);
    expect(second.sourceBytes, 160);
    expect(second.deviceId, 'device-A');
  });

  test('an identical re-export from another device mints a new identity without quarantine', () async {
    const fileId = 1718200044;
    final path = _root.exportPath(fileId);
    final device = await _deviceFor(frames: 1);
    addTearDown(device.close);
    final index = ExportProvenanceIndex(enabled: false);
    final service = _collisionService(index, deviceId: 'device-A');
    addTearDown(service.dispose);
    final bytes = _expectedPayload(1);

    await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    final first = index.recordFor(path);
    expect(first, isNotNull);
    expect(first!.identity, greaterThanOrEqualTo(1));

    service.deviceId = 'device-B';
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId, 1)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(saved, [path]);
    expect(await File(path).readAsBytes(), bytes);
    expect(
      await _quarantineFiles(),
      isEmpty,
      reason: 'identical bytes never need preservation',
    );
    final second = index.recordFor(path);
    expect(second, isNotNull);
    expect(second!.identity, greaterThan(first.identity));
    expect(second.sourceVersion, 1);
    expect(second.sourceBytes, 160);
    expect(second.deviceId, 'device-B');
  });
}

WifiExportService _collisionService(
  ExportProvenanceIndex index, {
  required String? deviceId,
}) {
  final service = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    fileDoneGrace: Duration.zero,
    publisher: LocalExportPublisher(index: index),
  );
  service.deviceId = deviceId;
  return service;
}
