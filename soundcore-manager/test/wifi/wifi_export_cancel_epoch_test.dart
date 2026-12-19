// Cancel epoch and publish-boundary checks for Wi-Fi export.
//
// A cancel is a one-shot event, but the session-wide `cancelled` flag is
// cleared by the next `openSoftAp`. These cases start a new session in the
// same synchronous turn as `cancel()`, so the old transfer coroutine wakes up
// with the flag already cleared and must reject publication using its
// captured epoch/session token instead. A `.part` symlink case pins the
// on-disk length verification before publication.
//
// All servers bind 127.0.0.1 on port 0; no real device or network is used.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

late AppTestRoot _root;
HttpOverrides? _previousHttpOverrides;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

class _FakeBleLink {
  _FakeBleLink(this.port);

  final int port;
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);
  final List<List<int>> writtenFrames = [];

  Stream<DecodedPacket> get stream => _controller.stream;

  Future<void> write(List<int> frame) async {
    writtenFrames.add(List<int>.of(frame));
    if (frame.length < 7) return;
    if (frame[5] == RxCmd.transportType && frame[6] == RxCmd.wifiConfigId) {
      _controller.add(
        wifiConfigReadyPacket(port: port, ip: '127.0.0.1'),
      );
    }
  }

  Future<void> dispose() => _controller.close();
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_epoch_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    await _clearRoot();
  });

  tearDown(() async {
    HttpOverrides.global = _previousHttpOverrides;
  });

  test(
    'cancel before head followed by a new openSoftAp still discards the old attempt',
    () async {
      const fileId = 1718000101;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final requestSeen = Completer<void>();
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          // Deliberately send no head: the cancel lands while the transfer is
          // waiting for the device file header.
        },
      );
      addTearDown(device.close);
      final ble = _FakeBleLink(device.endpoint.port);
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      await requestSeen.future.timeout(const Duration(seconds: 5));
      expect(File(partPath).existsSync(), isTrue);
      expect(File(path).existsSync(), isFalse);

      // Same synchronous turn: cancel the old attempt, then start a new
      // session that clears the session-wide cancelled flag.
      final cancelFuture = service.cancel();
      final openFuture = service.openSoftAp(
        ssid: 'WiFi-next',
        password: 'pw-next',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );

      final endpoint = await openFuture.timeout(const Duration(seconds: 3));
      final saved = await transfer.timeout(const Duration(seconds: 5));
      await cancelFuture.timeout(const Duration(seconds: 1));
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(endpoint.port, device.endpoint.port);
      expect(endpoint.ip, '127.0.0.1');
      expect(endpoint.ssid, 'WiFi-next');
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.error, isNull);
      expect(File(path).existsSync(), isFalse);
      expect(File(partPath).existsSync(), isFalse);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
      expect(device.connections, 1);
      expect(device.requestedFileIds, [fileId]);
    },
  );

  test(
    'cancel inside the done grace followed by a new openSoftAp publishes nothing',
    () async {
      const fileId = 1718000201;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          session
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileHeadId,
              shortHeadPayload(id, 166),
            ))
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              plainSlicePayload(0),
            ));
          // No 1A0A: the transfer must wait inside the device-done grace.
        },
      );
      addTearDown(device.close);
      final ble = _FakeBleLink(device.endpoint.port);
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      await _waitUntil(
        () => service.deviceDoneGraceWaits >= 1,
        reason: 'transfer to enter the device-done grace wait',
      );
      expect(File(partPath).existsSync(), isTrue);
      expect(File(path).existsSync(), isFalse);

      // Cancel and start the next session in the same synchronous turn while
      // the old coroutine is parked in the grace wait.
      final cancelFuture = service.cancel();
      final openFuture = service.openSoftAp(
        ssid: 'WiFi-next',
        password: 'pw-next',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );

      final saved = await transfer.timeout(const Duration(seconds: 2));
      final endpoint = await openFuture.timeout(const Duration(seconds: 2));
      await cancelFuture.timeout(const Duration(seconds: 1));
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(endpoint.port, device.endpoint.port);
      expect(endpoint.ssid, 'WiFi-next');
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.error, isNull);
      expect(File(path).existsSync(), isFalse);
      expect(File(partPath).existsSync(), isFalse);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
    },
  );

  test(
    'cancel during a gated commit journal write followed by a new openSoftAp leaves only a self-healing record',
    () async {
      const fileId = 1718000301;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final store = _GateJournalStore(gateWriteCall: 2);
      final ble = _FakeBleLink(device.endpoint.port);
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        journal: store,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      await store.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2, reason: 'seed is call 1, commit is call 2');
      expect(File(partPath).existsSync(), isTrue);
      expect(File(path).existsSync(), isFalse);

      final cancelFuture = service.cancel();
      final openFuture = service.openSoftAp(
        ssid: 'WiFi-next',
        password: 'pw-next',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      store.writeRelease.complete();

      final endpoint = await openFuture.timeout(const Duration(seconds: 3));
      final saved = await transfer.timeout(const Duration(seconds: 6));
      await cancelFuture.timeout(const Duration(seconds: 1));
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(endpoint.port, device.endpoint.port);
      expect(endpoint.ssid, 'WiFi-next');
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.error, isNull);
      expect(File(path).existsSync(), isFalse);
      expect(File(partPath).existsSync(), isFalse);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);

      // The commit record reached the journal before the publish guard
      // rejected the rename; reloading shows the self-healing record.
      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.items.single.committedBytes, 160);
      expect(await _journalFile().exists(), isTrue);

      final probe = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
      );
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);
    },
  );

  test(
    'a .part symlink to /dev/null fails closed on the on-disk length check',
    () async {
      const fileId = 1718000401;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      await _root.exportsDir.create(recursive: true);
      final link = Link(partPath);
      await link.create('/dev/null');
      addTearDown(() async {
        try {
          if (FileSystemEntity.typeSync(partPath, followLinks: false) ==
              FileSystemEntityType.link) {
            await link.delete();
          }
        } catch (_) {}
      });
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);

      Object? failure;
      try {
        await service
            .transferFiles(
              endpoint: device.endpoint,
              files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
              useSsl: false,
            )
            .timeout(const Duration(seconds: 8));
      } catch (error) {
        failure = error;
      }

      expect(failure, isA<StateError>());
      final message = (failure! as StateError).message;
      expect(message, contains('未接收完整文件'));
      expect(message, contains('0/160'));
      expect(service.current.phase, ExportPhase.error);
      expect(
        File(path).existsSync(),
        isFalse,
        reason: 'a zero-length .part is never published as .opus',
      );
      expect(
        await File('/dev/null').exists(),
        isTrue,
        reason: 'the symlink target must never be deleted',
      );
    },
  );
}
