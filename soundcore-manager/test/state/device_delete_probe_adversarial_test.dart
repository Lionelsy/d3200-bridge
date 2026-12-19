// Adversarial probe-gate timing for automatic device deletion.
//
// The bounded Opus probe runs before any `1A/10` delete intent. A probe that
// throws must fail closed without escaping; a pending probe must not write
// after the user disables auto-delete, after a claim is replaced, or after the
// controller is disposed.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
const int _frameBytes = buttonFrameBytes;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_probe_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    final exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    await exports.create(recursive: true);
  });

  group('offline delete claims', () {
    test('a throwing probe keeps the claim and device file, then a repaired '
        'file completes after the bytes identity changes', () async {
      final id = _newFileId();
      final entry = _entry(id, frames: 100);
      final path = await _writeOpus(id, 100);
      final ble = _ClaimBle();
      var calls = 0;
      var throwProbe = true;
      final c = _controller(
        ble: ble,
        deleteFlushDelay: const Duration(seconds: 5),
        probe: (path) async {
          calls++;
          if (throwProbe) throw StateError('probe exploded');
          return OpusSampleVerdict.ok;
        },
      );
      c.files = [entry];
      c.localPathsByFileId[id] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: id,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      await expectLater(
        c.completeOfflineDeleteClaimsForTesting({id}),
        completes,
        reason: 'a probe exception is a fail-closed verdict, not a crash',
      );
      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
      expect(calls, 1);
      final kept = c.deviceDeleteStatusForFileId(id)!;
      expect(kept.stage, DeviceDeleteStage.kept);
      expect(kept.reason, DeviceDeleteReason.localIncomplete);
      expect(kept.localCopyConfirmed, isFalse);
      expect(File(path).lengthSync(), entry.payloadBytes,
          reason: 'the device copy is kept while the local file is unproven');

      // Same path/length/mtime is remembered as a failure and not re-probed.
      await c.completeOfflineDeleteClaimsForTesting({id});
      expect(calls, 1);
      expect(c.offlineDeleteClaimCount, 1);

      // Rewrite the bytes (same exact length, newer mtime) and let it pass.
      throwProbe = false;
      final bytes = Uint8List(entry.payloadBytes);
      bytes.fillRange(0, bytes.length, 1);
      await File(path).writeAsBytes(bytes, flush: true);
      File(path).setLastModifiedSync(DateTime.now().add(const Duration(days: 1)));
      await c.completeOfflineDeleteClaimsForTesting({id});

      expect(calls, 2);
      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteIds, [id]);
      expect(ble.deleteFrames, isEmpty,
          reason: 'the flush delay has not elapsed yet');
    });

    test('replacing a claim during its probe skips only that claim and still '
        'processes the remaining claims', () async {
      final firstId = _newFileId();
      final secondId = _newFileId();
      final firstEntry = _entry(firstId, frames: 60);
      final secondEntry = _entry(secondId, frames: 60);
      final firstPath = await _writeOpus(firstId, 60);
      final secondPath = await _writeOpus(secondId, 60);
      final ble = _ClaimBle();
      final gate = Completer<OpusSampleVerdict>();
      final probed = <String>[];
      final c = _controller(
        ble: ble,
        deleteFlushDelay: const Duration(seconds: 5),
        probe: (path) {
          probed.add(path);
          if (probed.length == 1) return gate.future;
          return Future.value(OpusSampleVerdict.ok);
        },
      );
      c.files = [firstEntry, secondEntry];
      c.localPathsByFileId[firstId] = firstPath;
      c.localPathsByFileId[secondId] = secondPath;
      c.seedOfflineDeleteClaimForTesting(
        fileId: firstId,
        opusPath: firstPath,
        manifestBytes: firstEntry.payloadBytes,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: secondId,
        opusPath: secondPath,
        manifestBytes: secondEntry.payloadBytes,
      );

      final pending = c.completeOfflineDeleteClaimsForTesting({
        firstId,
        secondId,
      });
      await _until(() => probed.isNotEmpty, reason: 'first claim probe');
      // Replace the first claim with a different manifest while the first
      // probe is still awaiting.
      c.seedOfflineDeleteClaimForTesting(
        fileId: firstId,
        opusPath: firstPath,
        manifestBytes: firstEntry.payloadBytes - 1,
      );
      gate.complete(OpusSampleVerdict.ok);
      await pending;

      expect(probed, [firstPath, secondPath],
          reason: 'the stale claim must continue to the next one');
      expect(c.offlineDeleteClaimCount, 1,
          reason: 'the replacement claim stays pending');
      expect(c.pendingDeviceDeleteIds, [secondId]);
      expect(ble.deleteFrames, isEmpty);
      final firstStatus = c.deviceDeleteStatusForFileId(firstId);
      expect(firstStatus?.stage, isNot(DeviceDeleteStage.deleted));
    });

    test('disposing while a claim probe is pending never writes a delete',
        () async {
      final id = _newFileId();
      final entry = _entry(id, frames: 60);
      final path = await _writeOpus(id, 60);
      final ble = _ClaimBle();
      final gate = Completer<OpusSampleVerdict>();
      var probed = false;
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        opusSampleProbe: (path) {
          probed = true;
          return gate.future;
        },
        deviceDeleteFlushDelay: const Duration(milliseconds: 20),
        fileListQuietWindow: const Duration(milliseconds: 10),
        fileListRunTimeout: const Duration(milliseconds: 100),
      )
        ..encryptReady = true
        ..connected = true;
      c.files = [entry];
      c.localPathsByFileId[id] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: id,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      final pending = c.completeOfflineDeleteClaimsForTesting({id});
      await _until(() => probed, reason: 'probe started');
      c.dispose();
      gate.complete(OpusSampleVerdict.ok);
      await pending;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(ble.deleteFrames, isEmpty);
      expect(File(path).existsSync(), isTrue);
    });
  });

  group('automatic delete flush', () {
    test('a throwing probe retires the candidate, keeps the device file and '
        'never spends the retry ladder on a delete write', () async {
      final ble = _FlushBle();
      final store = await _identityStore();
      var probeCalls = 0;
      final c = _controllerWithTake(
        ble,
        store: store,
        probe: (path) async {
          probeCalls++;
          throw StateError('probe failed');
        },
        retryDelays: const [Duration(milliseconds: 30)],
      );
      final id = _newFileId();
      await _take(c, ble, id, frames: 3);
      c.files = [_entry(id, frames: 3)];
      await _finish(c, ble);

      await _until(
        () => c.deviceDeleteStatusForFileId(id)?.stage ==
            DeviceDeleteStage.kept,
        reason: 'flush settled as kept',
      );
      final kept = c.deviceDeleteStatusForFileId(id)!;
      expect(kept.stage, DeviceDeleteStage.kept);
      expect(kept.reason, DeviceDeleteReason.localIncomplete);
      expect(kept.localCopyConfirmed, isFalse);
      expect(ble.deleteFrames, isEmpty);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(probeCalls, 1);
      expect(File(_root.exportPath(id)).existsSync(), isTrue,
          reason: 'the local file must never be deleted on the device path');
      expect(c.files.any((entry) => entry.fileId == id), isTrue);

      // Past the retry delay there must still be no delete write: the failed
      // probe retires the candidate instead of leaving it for a retry.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(ble.deleteFrames, isEmpty);
      expect(probeCalls, 1);
      expect(c.pendingDeviceDeleteCount, 0);
    });

    test('turning auto-delete off while the flush probe is pending clears the '
        'candidate and blocks the write', () async {
      final ble = _FlushBle();
      final store = await _identityStore();
      final gate = Completer<OpusSampleVerdict>();
      var probed = false;
      final c = _controllerWithTake(
        ble,
        store: store,
        probe: (path) {
          probed = true;
          return gate.future;
        },
      );
      final id = _newFileId();
      await _take(c, ble, id, frames: 3);
      c.files = [_entry(id, frames: 3)];
      await _finish(c, ble);
      await _until(() => probed, reason: 'flush probe pending');

      c.setAutoDeleteDeviceRecordings(false);
      gate.complete(OpusSampleVerdict.ok);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(ble.deleteFrames, isEmpty);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(c.deviceDeleteStatusForFileId(id), isNull);
      expect(File(_root.exportPath(id)).existsSync(), isTrue);
    });

    test('disposing while the flush probe is pending never writes a delete',
        () async {
      final ble = _FlushBle();
      final store = await _identityStore();
      final gate = Completer<OpusSampleVerdict>();
      var probed = false;
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        takeIdentityStore: store,
        opusSampleProbe: (path) {
          probed = true;
          return gate.future;
        },
        deviceStartProbeTimeout: const Duration(milliseconds: 40),
        deviceDeleteFlushDelay: const Duration(milliseconds: 20),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 30)],
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 20),
        fileListPageTimeout: const Duration(milliseconds: 300),
        fileListRunTimeout: const Duration(seconds: 1),
      )
        ..autoRealtime = false
        ..encryptReady = true
        ..connected = true
        ..phase = AppPhase.ready
        ..activeDevice = ScannedDevice(
          id: 'dev-a',
          name: 'soundcore Work',
          rssi: -50,
        );
      final id = _newFileId();
      await _take(c, ble, id, frames: 3);
      c.files = [_entry(id, frames: 3)];
      await _finish(c, ble);
      await _until(() => probed, reason: 'flush probe pending');

      c.dispose();
      gate.complete(OpusSampleVerdict.ok);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(ble.deleteFrames, isEmpty);
      expect(File(_root.exportPath(id)).existsSync(), isTrue);
    });
  });
}

// ── fixtures ────────────────────────────────────────────────────────────

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

Future<String> _writeOpus(int id, int frames) async {
  final path = p.join(_root.exportsDir.path, '$id.opus');
  await File(path).writeAsBytes(Uint8List(frames * 160), flush: true);
  return path;
}

class _FlushBle extends ButtonBle {
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      // A non-empty inventory omitting the target confirms a delete in one
      // generation; tests assert whether the write happens at all.
      listEntries = {999999999: 20};
      listCurrentFileId = null;
    }
    await super.writeCommand(frame);
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    if (connectedFlag) emitConnection(false);
  }
}

class _ClaimBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
  }

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

RecorderController _controller({
  required _ClaimBle ble,
  required Future<OpusSampleVerdict> Function(String path) probe,
  required Duration deleteFlushDelay,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    opusSampleProbe: probe,
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListRunTimeout: const Duration(milliseconds: 100),
  )
    ..encryptReady = true
    ..connected = true;
  addTearDown(c.dispose);
  return c;
}

RecorderController _controllerWithTake(
  _FlushBle ble, {
  required TakeIdentityStore store,
  required Future<OpusSampleVerdict> Function(String path) probe,
  List<Duration>? retryDelays,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: store,
    opusSampleProbe: probe,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays:
        retryDelays ?? const [Duration(milliseconds: 40)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 1),
  );
  c
    ..autoRealtime = false
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready
    ..activeDevice = ScannedDevice(
      id: 'dev-a',
      name: 'soundcore Work',
      rssi: -50,
    );
  addTearDown(c.dispose);
  return c;
}

Future<void> _take(
  RecorderController c,
  _FlushBle ble,
  int id, {
  required int frames,
}) async {
  ble.stageList(fileId: id, frames: frames, duration: frames * 20);
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(id);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == id,
    reason: 'live take $id',
  );
  for (var seq = 0; seq < frames; seq++) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == frames * _frameBytes,
    reason: 'bytes received for $id',
  );
  final path = _root.exportPath(id);
  await _until(
    () =>
        File(path).existsSync() &&
        File(path).lengthSync() == frames * _frameBytes,
    reason: 'local copy flushed for $id',
  );
}

Future<void> _finish(RecorderController c, _FlushBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device stop confirmed');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
  await _until(() => !c.blocksNewTake, reason: 'finalize settled');
}

Future<TakeIdentityStore> _identityStore() async {
  final dir = await _root.root.createTemp('delete_probe_identity_');
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  await store.load();
  addTearDown(() async {
    await store.close();
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 11000 + _idCounter++;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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
