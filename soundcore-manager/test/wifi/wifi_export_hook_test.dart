// Service-level behaviour of the WifiExportService beforeTeardown hook.
//
// The hook lets the controller verify exported files after the raw done
// emission and before the hotspot teardown reconnects BLE and closes Wi-Fi.
// These tests drive the real service against a loopback ScriptedWifiDevice
// (127.0.0.1 on a system-assigned port) with an event recorder on the
// reconnect/close-Wi-Fi seams and a temporary app root for the journal and
// exported files.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_digest.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

late AppTestRoot _root;
HttpOverrides? _previousHttpOverrides;

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

/// One 20 ms frame: payload 160 B, announced by a 166 B transport head.
OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: OfflineFileEntry.listUnitsPerFrame,
);

/// Records the teardown events in order: `reconnect` when the service asks
/// BLE to reconnect and `close-wifi` when the close-WiFi command is written.
class _TeardownRecorder {
  _TeardownRecorder(this.events);

  final List<String> events;
  int reconnectCalls = 0;
  int closeWifiCalls = 0;

  Future<bool> reconnect() async {
    reconnectCalls++;
    events.add('reconnect');
    return true;
  }

  Future<void> bleWrite(List<int> frame) async {
    if (frame.length >= 7 &&
        frame[5] == RxCmd.transportType &&
        frame[6] == RxCmd.wifiCloseId) {
      closeWifiCalls++;
      events.add('close-wifi');
    }
  }
}

/// Loopback BLE link that answers the SoftAP configuration command (1A/05)
/// with a ready endpoint pointing at the loopback device, so `openSoftAp`
/// resolves without any real hardware.
class _ConfigBleLink {
  _ConfigBleLink(this.port);

  final int port;
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get packets => _packets.stream;

  Future<void> answerConfig(List<int> frame) async {
    if (frame.length >= 7 &&
        frame[5] == RxCmd.transportType &&
        frame[6] == RxCmd.wifiConfigId) {
      _packets.add(wifiConfigReadyPacket(port: port, ip: '127.0.0.1'));
    }
  }

  Future<void> dispose() => _packets.close();
}

/// Real service whose [continuePendingBatch] resume runs over plain `ws`
/// against the loopback [ScriptedWifiDevice] (which has no TLS listener); the
/// production default stays `useSsl: true`. Everything else is the real
/// service.
class _PlainResumeService extends WifiExportService {
  _PlainResumeService({
    required super.blePackets,
    required super.bleWrite,
    super.reconnectBleForClose,
  }) : super(fileDoneGrace: Duration.zero);

  @override
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) {
    return super.continuePendingBatchTo(
      endpoint,
      useSsl: false,
      beforeTeardown: beforeTeardown,
    );
  }
}

WifiExportService _service(
  _TeardownRecorder teardown, {
  Duration beforeTeardownTimeout =
      WifiExportService.defaultBeforeTeardownTimeout,
  String? deviceId,
  Stream<DecodedPacket>? blePackets,
  Future<void> Function(List<int>)? bleWrite,
}) {
  final service = WifiExportService(
    blePackets: blePackets ?? const Stream<DecodedPacket>.empty(),
    bleWrite: bleWrite ?? teardown.bleWrite,
    fileDoneGrace: Duration.zero,
    beforeTeardownTimeout: beforeTeardownTimeout,
    reconnectBleForClose: teardown.reconnect,
  );
  service.deviceId = deviceId;
  return service;
}

/// Records `progress:done` in [events] when the raw done snapshot is emitted.
StreamSubscription<ExportProgress> _recordRawDone(
  WifiExportService service,
  List<String> events,
) {
  return service.progress.listen((progress) {
    if (progress.phase == ExportPhase.done) events.add('progress:done');
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_hook_');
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
    'hook runs once after raw done and before reconnect and close-wifi',
    () async {
      const firstId = 1700000101;
      const secondId = 1700000102;
      final expectedPaths = [
        _root.exportPath(firstId),
        _root.exportPath(secondId),
      ];
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final events = <String>[];
      final teardown = _TeardownRecorder(events);
      final service = _service(teardown);
      addTearDown(service.dispose);
      final progressSub = _recordRawDone(service, events);
      addTearDown(progressSub.cancel);

      final hookCalls = <List<String>>[];
      ExportPhase? phaseWhenHookStarted;
      final paths = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(firstId), _entry(secondId)],
            useSsl: false,
            beforeTeardown: (committed) async {
              phaseWhenHookStarted = service.current.phase;
              // The progress stream delivers asynchronously; let the queued
              // done event arrive before recording the hook event so the
              // recorded order matches the emission order.
              await Future<void>.delayed(Duration.zero);
              events.add('hook');
              hookCalls.add(committed);
            },
          )
          .timeout(const Duration(seconds: 10));

      expect(
        hookCalls,
        hasLength(1),
        reason: 'the hook runs exactly once for the whole transfer',
      );
      expect(paths, expectedPaths);
      expect(
        phaseWhenHookStarted,
        ExportPhase.done,
        reason: 'the raw done state is published before the hook starts',
      );
      final committed = hookCalls.single;
      expect(committed, paths, reason: 'the hook receives the returned paths');
      expect(
        () => committed.add('extra'),
        throwsUnsupportedError,
        reason: 'the hook receives an unmodifiable copy of the paths',
      );
      expect(
        events,
        ['progress:done', 'hook', 'reconnect', 'close-wifi'],
        reason:
            'the hook runs after raw done and before reconnect and '
            'the close-WiFi write',
      );
      expect(teardown.reconnectCalls, 1);
      expect(teardown.closeWifiCalls, 1);
    },
  );

  test('nothing-remained transfer still runs the hook', () async {
    const fileId = 1700000201;
    final path = _root.exportPath(fileId);
    final bytes = List<int>.generate(160, (i) => (i * 13 + 7) & 0xFF);
    await File(path).parent.create(recursive: true);
    await File(path).writeAsBytes(bytes, flush: true);
    final digest = wifiExportContentDigestOfBytes(bytes);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            committedBytes: 160,
            state: WifiExportItemState.published,
            contentDigest: digest,
          ),
        ],
      ),
    );
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(teardown, deviceId: 'device-A');
    addTearDown(service.dispose);
    final progressSub = _recordRawDone(service, events);
    addTearDown(progressSub.cancel);

    final hookCalls = <List<String>>[];
    final paths = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId)],
          useSsl: false,
          beforeTeardown: (committed) async {
            await Future<void>.delayed(Duration.zero);
            events.add('hook');
            hookCalls.add(committed);
          },
        )
        .timeout(const Duration(seconds: 10));

    expect(
      device.connections,
      0,
      reason: 'a plan with nothing remaining never opens a WebSocket',
    );
    expect(
      hookCalls,
      hasLength(1),
      reason: 'the nothing-remained path still runs the hook exactly once',
    );
    expect(paths, [path]);
    final committed = hookCalls.single;
    expect(committed, [
      path,
    ], reason: 'the hook receives the plan committed paths');
    expect(
      () => committed.add('extra'),
      throwsUnsupportedError,
      reason: 'the hook receives an unmodifiable copy of the paths',
    );
    expect(events, [
      'progress:done',
      'hook',
      'reconnect',
      'close-wifi',
    ], reason: 'the hook runs after raw done and before teardown');
    expect(teardown.reconnectCalls, 1);
    expect(teardown.closeWifiCalls, 1);
  });

  // Guard: the hook must stay uncalled on transfers that
  // never reach a raw done emission.
  test('cancelled, failed and empty transfers never call the hook', () async {
    var hookCalls = 0;
    Future<void> countingHook(List<String> committed) async {
      hookCalls++;
    }

    // 1. Empty file list: a normal return with no transfer and no raw done.
    final emptyDevice = await ScriptedWifiDevice.start();
    addTearDown(emptyDevice.close);
    final emptyEvents = <String>[];
    final emptyService = _service(_TeardownRecorder(emptyEvents));
    addTearDown(emptyService.dispose);
    final emptySub = _recordRawDone(emptyService, emptyEvents);
    addTearDown(emptySub.cancel);
    final emptyPaths = await emptyService
        .transferFiles(
          endpoint: emptyDevice.endpoint,
          files: const [],
          useSsl: false,
          beforeTeardown: countingHook,
        )
        .timeout(const Duration(seconds: 10));
    expect(emptyPaths, isEmpty);
    expect(emptyDevice.connections, 0);
    expect(emptyEvents, isEmpty, reason: 'an empty transfer emits no raw done');
    expect(hookCalls, 0, reason: 'an empty transfer never calls the hook');

    // 2. Cancel mid-transfer, after the head and before any done emission.
    final requestSeen = Completer<void>();
    final cancelDevice = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session.send(
          rxFrame(
            RxCmd.transportType,
            RxCmd.fileHeadId,
            shortHeadPayload(id, OfflineFileEntry.transportBytesPerFrame),
          ),
        );
        if (!requestSeen.isCompleted) requestSeen.complete();
      },
    );
    addTearDown(cancelDevice.close);
    final cancelEvents = <String>[];
    final cancelService = _service(_TeardownRecorder(cancelEvents));
    addTearDown(cancelService.dispose);
    final cancelSub = _recordRawDone(cancelService, cancelEvents);
    addTearDown(cancelSub.cancel);
    final cancelTransfer = cancelService.transferFiles(
      endpoint: cancelDevice.endpoint,
      files: [_entry(1700000301)],
      useSsl: false,
      beforeTeardown: countingHook,
    );
    await requestSeen.future.timeout(const Duration(seconds: 10));
    await cancelService.cancel();
    final cancelledPaths = await cancelTransfer.timeout(
      const Duration(seconds: 10),
    );
    expect(cancelledPaths, isEmpty);
    expect(
      cancelEvents.where((event) => event == 'progress:done'),
      isEmpty,
      reason: 'a cancelled transfer never reaches the raw done emission',
    );
    expect(hookCalls, 0, reason: 'a cancelled transfer never calls the hook');

    // 3. WebSocket failure: the rejecting server fails every attempt.
    final rejecting = await startRejectingHttpServer();
    addTearDown(rejecting.close);
    final wsFailService = _service(_TeardownRecorder(<String>[]));
    addTearDown(wsFailService.dispose);
    await expectLater(
      wsFailService
          .transferFiles(
            endpoint: rejecting.endpoint,
            files: [_entry(1700000302)],
            useSsl: false,
            beforeTeardown: countingHook,
          )
          .timeout(const Duration(seconds: 15)),
      throwsA(isA<StateError>()),
    );
    expect(rejecting.connections, 3);
    expect(hookCalls, 0, reason: 'a WebSocket failure never calls the hook');

    // 4. Rejected file head (errorCode 1) before any data: the transfer
    // throws and never reaches done.
    const rejectedId = 1700000303;
    final rejectedHead = keyedHeadPayload(
      fileId: rejectedId,
      fileSize: OfflineFileEntry.transportBytesPerFrame,
      nonce: Uint8List(16),
      encryptedFileKey: Uint8List(46),
      sessionNonce: Uint8List(16),
      errorCode: 1,
    );
    final rejectedDevice = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session.send(
          rxFrame(RxCmd.transportType, RxCmd.fileHeadId, rejectedHead),
        );
      },
    );
    addTearDown(rejectedDevice.close);
    final rejectedService = _service(_TeardownRecorder(<String>[]));
    addTearDown(rejectedService.dispose);
    await expectLater(
      rejectedService
          .transferFiles(
            endpoint: rejectedDevice.endpoint,
            files: [_entry(rejectedId)],
            useSsl: false,
            beforeTeardown: countingHook,
          )
          .timeout(const Duration(seconds: 10)),
      throwsA(isA<WifiExportStateError>()),
    );
    expect(hookCalls, 0, reason: 'a rejected head never calls the hook');
  });

  test(
    'throwing hook never blocks teardown or changes returned paths',
    () async {
      const firstId = 1700000401;
      const secondId = 1700000402;
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final teardown = _TeardownRecorder(<String>[]);
      final service = _service(teardown);
      addTearDown(service.dispose);

      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      // Synchronous throw variant.
      var syncCalls = 0;
      Future<void> throwSynchronously(List<String> committed) {
        syncCalls++;
        throw StateError('sync hook secret');
      }

      final syncPaths = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(firstId)],
            useSsl: false,
            beforeTeardown: throwSynchronously,
          )
          .timeout(const Duration(seconds: 10));

      expect(
        syncCalls,
        1,
        reason: 'the hook is invoked even when it throws synchronously',
      );
      expect(
        syncPaths,
        [_root.exportPath(firstId)],
        reason:
            'a synchronously throwing hook does not change the returned paths',
      );
      expect(
        teardown.reconnectCalls,
        1,
        reason: 'teardown still runs after a synchronous hook throw',
      );
      expect(teardown.closeWifiCalls, 1);
      final syncLogs = logs
          .where((line) => line.contains('beforeTeardown hook failed'))
          .toList();
      expect(
        syncLogs,
        hasLength(1),
        reason: 'exactly one log line for a throwing hook',
      );
      expect(
        syncLogs.single,
        endsWith('beforeTeardown hook failed: StateError'),
      );
      expect(
        syncLogs.single,
        isNot(contains('sync hook secret')),
        reason: 'the log line is content-free (runtimeType only)',
      );

      logs.clear();

      // Asynchronous error variant.
      var asyncCalls = 0;
      Future<void> throwAsynchronously(List<String> committed) async {
        asyncCalls++;
        await Future<void>.delayed(Duration.zero);
        throw const FormatException('async hook secret');
      }

      final asyncPaths = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [_entry(firstId), _entry(secondId)],
            useSsl: false,
            beforeTeardown: throwAsynchronously,
          )
          .timeout(const Duration(seconds: 10));

      expect(
        asyncCalls,
        1,
        reason: 'the hook is invoked once for the async throwing variant',
      );
      expect(
        asyncPaths,
        [_root.exportPath(firstId), _root.exportPath(secondId)],
        reason:
            'an asynchronously failing hook does not change the returned paths',
      );
      expect(
        teardown.reconnectCalls,
        2,
        reason: 'teardown still runs after an asynchronous hook error',
      );
      expect(teardown.closeWifiCalls, 2);
      final asyncLogs = logs
          .where((line) => line.contains('beforeTeardown hook failed'))
          .toList();
      expect(
        asyncLogs,
        hasLength(1),
        reason: 'exactly one log line for an asynchronously failing hook',
      );
      expect(
        asyncLogs.single,
        endsWith('beforeTeardown hook failed: FormatException'),
      );
      expect(
        asyncLogs.single,
        isNot(contains('async hook secret')),
        reason: 'the log line is content-free (runtimeType only)',
      );
    },
  );

  test('hanging hook is abandoned at beforeTeardownTimeout while teardown still runs', () async {
    const fileId = 1700000501;
    final path = _root.exportPath(fileId);
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(
      teardown,
      beforeTeardownTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(service.dispose);
    final progressSub = _recordRawDone(service, events);
    addTearDown(progressSub.cancel);

    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    var hookCalls = 0;
    final never = Completer<void>();
    final paths = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId)],
          useSsl: false,
          beforeTeardown: (committed) async {
            hookCalls++;
            await Future<void>.delayed(Duration.zero);
            events.add('hook');
            await never.future;
          },
        )
        .timeout(const Duration(seconds: 10));

    expect(
      hookCalls,
      1,
      reason: 'the hanging hook is invoked once and then abandoned',
    );
    expect(paths, [
      path,
    ], reason: 'the timed-out hook does not change the returned paths');
    expect(events, [
      'progress:done',
      'hook',
      'reconnect',
      'close-wifi',
    ], reason: 'teardown is not blocked by the hanging hook');
    expect(teardown.reconnectCalls, 1);
    expect(teardown.closeWifiCalls, 1);
    final hookLogs = logs
        .where((line) => line.contains('beforeTeardown hook failed'))
        .toList();
    expect(
      hookLogs,
      hasLength(1),
      reason: 'the timeout is reported once without hook content',
    );
    expect(
      hookLogs.single,
      endsWith('beforeTeardown hook failed: TimeoutException'),
    );
  });

  test('cancel during the hook runs cleanup exactly once', () async {
    const fileId = 1700000601;
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(teardown);
    addTearDown(service.dispose);

    final hookEntered = Completer<void>();
    final hookGate = Completer<void>();
    var hookCalls = 0;
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId)],
      useSsl: false,
      beforeTeardown: (committed) async {
        hookCalls++;
        events.add('hook');
        if (!hookEntered.isCompleted) hookEntered.complete();
        await hookGate.future;
      },
    );

    // Wait until the hook pauses the transfer, or until the transfer returns
    // without ever entering the hook, so a missing hook fails at the explicit
    // assertion below instead of a timeout.
    final transferReturned = Completer<void>();
    unawaited(
      transfer.then<void>(
        (_) {
          if (!transferReturned.isCompleted) transferReturned.complete();
        },
        onError: (Object _, StackTrace _) {
          if (!transferReturned.isCompleted) transferReturned.complete();
        },
      ),
    );
    await Future.any<void>([hookEntered.future, transferReturned.future]);
    final cancelledWhileHookPending =
        hookEntered.isCompleted && !transferReturned.isCompleted;

    await service.cancel();
    if (!hookGate.isCompleted) hookGate.complete();
    await transfer.timeout(const Duration(seconds: 10));

    expect(
      hookCalls,
      1,
      reason: 'the hook runs once for the completed transfer',
    );
    expect(
      cancelledWhileHookPending,
      isTrue,
      reason: 'cancel() lands while the hook is still pending',
    );
    expect(
      teardown.reconnectCalls,
      1,
      reason: 'cleanup runs exactly once after a cancel during the hook',
    );
    expect(teardown.closeWifiCalls, 1);
    expect(service.current.phase, ExportPhase.idle);
  });

  test('continuePendingBatchTo runs the hook once after raw done and before teardown', () async {
    const fileId = 1700000701;
    final path = _root.exportPath(fileId);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
      ),
    );
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(teardown, deviceId: 'device-A');
    addTearDown(service.dispose);
    final progressSub = _recordRawDone(service, events);
    addTearDown(progressSub.cancel);

    final hookCalls = <List<String>>[];
    ExportPhase? phaseWhenHookStarted;
    final paths = await service
        .continuePendingBatchTo(
          device.endpoint,
          useSsl: false,
          beforeTeardown: (committed) async {
            phaseWhenHookStarted = service.current.phase;
            // The progress stream delivers asynchronously; let the queued
            // done event arrive before recording the hook event so the
            // recorded order matches the emission order.
            await Future<void>.delayed(Duration.zero);
            events.add('hook');
            hookCalls.add(committed);
          },
        )
        .timeout(const Duration(seconds: 10));

    expect(
      hookCalls,
      hasLength(1),
      reason: 'a resumed transfer runs the hook exactly once',
    );
    expect(paths, [path]);
    expect(
      phaseWhenHookStarted,
      ExportPhase.done,
      reason: 'the raw done state is published before the hook starts',
    );
    final committed = hookCalls.single;
    expect(committed, paths, reason: 'the hook receives the returned paths');
    expect(
      () => committed.add('extra'),
      throwsUnsupportedError,
      reason: 'the hook receives an unmodifiable copy of the paths',
    );
    expect(
      events,
      ['progress:done', 'hook', 'reconnect', 'close-wifi'],
      reason:
          'the resumed transfer runs the hook after raw done and before '
          'reconnect and the close-WiFi write',
    );
    expect(teardown.reconnectCalls, 1);
    expect(teardown.closeWifiCalls, 1);
    expect(device.connections, 1);
    expect(device.requestedFileIds, [fileId]);
  });

  test(
    'continuePendingBatch forwards the hook through the open SoftAP endpoint',
    () async {
      const fileId = 1700000801;
      final path = _root.exportPath(fileId);
      await WifiExportJournalStore().write(
        WifiExportPlan(
          targetDir: _root.exportsDir.path,
          deviceId: 'device-A',
          items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
        ),
      );
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final link = _ConfigBleLink(device.endpoint.port);
      addTearDown(link.dispose);
      final events = <String>[];
      final teardown = _TeardownRecorder(events);
      final service = _PlainResumeService(
        blePackets: link.packets,
        bleWrite: (frame) async {
          await teardown.bleWrite(frame);
          await link.answerConfig(frame);
        },
        reconnectBleForClose: teardown.reconnect,
      )..deviceId = 'device-A';
      addTearDown(service.dispose);
      final progressSub = _recordRawDone(service, events);
      addTearDown(progressSub.cancel);

      final endpoint = await service
          .openSoftAp(
            ssid: 'WiFi-hook',
            password: 'pw-hook',
            timeout: const Duration(seconds: 5),
            startupDelay: Duration.zero,
          )
          .timeout(const Duration(seconds: 10));
      expect(endpoint.port, device.endpoint.port);
      expect(
        events,
        isEmpty,
        reason: 'opening the SoftAP emits no raw done and no teardown',
      );

      final hookCalls = <List<String>>[];
      ExportPhase? phaseWhenHookStarted;
      final paths = await service
          .continuePendingBatch(
            beforeTeardown: (committed) async {
              phaseWhenHookStarted = service.current.phase;
              await Future<void>.delayed(Duration.zero);
              events.add('hook');
              hookCalls.add(committed);
            },
          )
          .timeout(const Duration(seconds: 10));

      expect(
        hookCalls,
        hasLength(1),
        reason:
            'continuePendingBatch forwards the hook to the resumed transfer',
      );
      expect(paths, [path]);
      expect(
        phaseWhenHookStarted,
        ExportPhase.done,
        reason: 'the raw done state is published before the hook starts',
      );
      final committed = hookCalls.single;
      expect(committed, paths, reason: 'the hook receives the returned paths');
      expect(
        () => committed.add('extra'),
        throwsUnsupportedError,
        reason: 'the hook receives an unmodifiable copy of the paths',
      );
      expect(
        events,
        ['progress:done', 'hook', 'reconnect', 'close-wifi'],
        reason:
            'the forwarded hook runs after raw done and before reconnect and '
            'the close-WiFi write',
      );
      expect(teardown.reconnectCalls, 1);
      expect(teardown.closeWifiCalls, 1);
      expect(device.connections, 1);
      expect(device.requestedFileIds, [fileId]);
    },
  );

  // Guard: continuePendingBatch and continuePendingBatchTo are
  // normal returns without a transfer, a raw done emission or a hook call when
  // pendingBatch() yields no plan.
  test('continuePendingBatch and continuePendingBatchTo with no remaining plan never call the hook', () async {
    var hookCalls = 0;
    Future<void> countingHook(List<String> committed) async {
      hookCalls++;
    }

    // 1. continuePendingBatchTo directly with no journal at all.
    final emptyDevice = await ScriptedWifiDevice.start();
    addTearDown(emptyDevice.close);
    final emptyEvents = <String>[];
    final emptyTeardown = _TeardownRecorder(emptyEvents);
    final emptyService = _service(emptyTeardown);
    addTearDown(emptyService.dispose);
    final emptySub = _recordRawDone(emptyService, emptyEvents);
    addTearDown(emptySub.cancel);
    final emptyPaths = await emptyService
        .continuePendingBatchTo(
          emptyDevice.endpoint,
          useSsl: false,
          beforeTeardown: countingHook,
        )
        .timeout(const Duration(seconds: 10));
    expect(emptyPaths, isEmpty);
    expect(emptyDevice.connections, 0);
    expect(
      emptyEvents,
      isEmpty,
      reason: 'no plan: no raw done, no hook and no teardown',
    );
    expect(emptyTeardown.reconnectCalls, 0);
    expect(emptyTeardown.closeWifiCalls, 0);
    expect(hookCalls, 0, reason: 'no plan means no hook (direct resume)');

    // 2. continuePendingBatch without a known endpoint fails without
    // requests and without touching the hook.
    final noEndpointDevice = await ScriptedWifiDevice.start();
    addTearDown(noEndpointDevice.close);
    final noEndpointEvents = <String>[];
    final noEndpointService = _service(_TeardownRecorder(noEndpointEvents));
    addTearDown(noEndpointService.dispose);
    final noEndpointSub = _recordRawDone(noEndpointService, noEndpointEvents);
    addTearDown(noEndpointSub.cancel);
    await expectLater(
      noEndpointService
          .continuePendingBatch(beforeTeardown: countingHook)
          .timeout(const Duration(seconds: 10)),
      throwsA(isA<WifiExportFailure>()),
    );
    expect(noEndpointDevice.connections, 0);
    expect(noEndpointEvents, isEmpty);
    expect(hookCalls, 0, reason: 'no endpoint means no hook');

    // 3. continuePendingBatch forwards to continuePendingBatchTo once an
    // open SoftAP provided the endpoint; the early exit still tears the
    // hotspot down, but never emits a raw done or calls the hook.
    final openDevice = await ScriptedWifiDevice.start();
    addTearDown(openDevice.close);
    final openLink = _ConfigBleLink(openDevice.endpoint.port);
    addTearDown(openLink.dispose);
    final openEvents = <String>[];
    final openTeardown = _TeardownRecorder(openEvents);
    final openService = _service(
      openTeardown,
      blePackets: openLink.packets,
      bleWrite: (frame) async {
        await openTeardown.bleWrite(frame);
        await openLink.answerConfig(frame);
      },
    );
    addTearDown(openService.dispose);
    final openSub = _recordRawDone(openService, openEvents);
    addTearDown(openSub.cancel);
    final endpoint = await openService
        .openSoftAp(
          ssid: 'WiFi-empty',
          password: 'pw-empty',
          timeout: const Duration(seconds: 5),
          startupDelay: Duration.zero,
        )
        .timeout(const Duration(seconds: 10));
    expect(endpoint.port, openDevice.endpoint.port);
    final openSaved = await openService
        .continuePendingBatch(beforeTeardown: countingHook)
        .timeout(const Duration(seconds: 10));
    expect(openSaved, isEmpty);
    expect(openDevice.connections, 0);
    expect(
      openEvents,
      ['reconnect', 'close-wifi'],
      reason:
          'the early exit tears the hotspot down without a raw done, a hook '
          'or an export error',
    );
    expect(openTeardown.reconnectCalls, 1);
    expect(openTeardown.closeWifiCalls, 1);
    expect(hookCalls, 0, reason: 'no remaining plan means no hook (resume)');

    // 4. An all-complete journal makes pendingBatch() clear it and report
    // null: no transfer, no WebSocket, no done and no hook.
    const completeId = 1700000901;
    final completePath = _root.exportPath(completeId);
    final completeBytes = List<int>.generate(160, (i) => (i * 7 + 3) & 0xFF);
    await File(completePath).parent.create(recursive: true);
    await File(completePath).writeAsBytes(completeBytes, flush: true);
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [
          WifiExportPlanItem(
            fileId: completeId,
            payloadBytes: 160,
            committedBytes: 160,
            state: WifiExportItemState.published,
            contentDigest: wifiExportContentDigestOfBytes(completeBytes),
          ),
        ],
      ),
    );
    final completeDevice = await ScriptedWifiDevice.start();
    addTearDown(completeDevice.close);
    final completeEvents = <String>[];
    final completeTeardown = _TeardownRecorder(completeEvents);
    final completeService = _service(completeTeardown, deviceId: 'device-A');
    addTearDown(completeService.dispose);
    final completeSub = _recordRawDone(completeService, completeEvents);
    addTearDown(completeSub.cancel);
    final completeSaved = await completeService
        .continuePendingBatchTo(
          completeDevice.endpoint,
          useSsl: false,
          beforeTeardown: countingHook,
        )
        .timeout(const Duration(seconds: 10));
    expect(completeSaved, isEmpty);
    expect(completeDevice.connections, 0);
    expect(
      completeEvents,
      isEmpty,
      reason: 'an all-complete plan: no raw done, no hook and no teardown',
    );
    expect(completeTeardown.reconnectCalls, 0);
    expect(completeTeardown.closeWifiCalls, 0);
    expect(hookCalls, 0, reason: 'an all-complete plan means no hook');
    expect(
      await WifiExportJournalStore().load(),
      isNull,
      reason: 'the all-complete journal is cleared without transferring',
    );

    // 5. A journal bound to another device is not a resumable plan: the
    // resume returns early and leaves the journal untouched.
    const foreignId = 1700000902;
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        deviceId: 'device-A',
        items: [WifiExportPlanItem(fileId: foreignId, payloadBytes: 160)],
      ),
    );
    final foreignDevice = await ScriptedWifiDevice.start();
    addTearDown(foreignDevice.close);
    final foreignEvents = <String>[];
    final foreignTeardown = _TeardownRecorder(foreignEvents);
    final foreignService = _service(foreignTeardown, deviceId: 'device-B');
    addTearDown(foreignService.dispose);
    final foreignSub = _recordRawDone(foreignService, foreignEvents);
    addTearDown(foreignSub.cancel);
    final foreignSaved = await foreignService
        .continuePendingBatchTo(
          foreignDevice.endpoint,
          useSsl: false,
          beforeTeardown: countingHook,
        )
        .timeout(const Duration(seconds: 10));
    expect(foreignSaved, isEmpty);
    expect(foreignDevice.connections, 0);
    expect(
      foreignEvents,
      isEmpty,
      reason: 'a foreign plan: no raw done, no hook and no teardown',
    );
    expect(foreignTeardown.reconnectCalls, 0);
    expect(foreignTeardown.closeWifiCalls, 0);
    expect(hookCalls, 0, reason: 'a foreign plan is not resumable');
    final foreignPlan = await WifiExportJournalStore().load();
    expect(foreignPlan?.deviceId, 'device-A');
    expect(foreignPlan?.remainingCount, 1);
  });

  // Guard: a transfer entry that is cancelled before the transfer body
  // starts throws without emitting a raw done or calling the hook: the
  // `_cancelled` throw in transferFiles and the pre-transfer
  // _throwIfSessionEnded throw in continuePendingBatchTo.
  test(
    'transfers cancelled before they start throw without calling the hook',
    () async {
      var hookCalls = 0;
      Future<void> countingHook(List<String> committed) async {
        hookCalls++;
      }

      // 1. transferFiles after cancel(): the pre-transfer _cancelled throw.
      final throwDevice = await ScriptedWifiDevice.start();
      addTearDown(throwDevice.close);
      final throwEvents = <String>[];
      final throwService = _service(_TeardownRecorder(throwEvents));
      addTearDown(throwService.dispose);
      final throwSub = _recordRawDone(throwService, throwEvents);
      addTearDown(throwSub.cancel);
      await throwService.cancel();
      await pumpEventQueue();
      await expectLater(
        throwService
            .transferFiles(
              endpoint: throwDevice.endpoint,
              files: [_entry(1700001001)],
              useSsl: false,
              beforeTeardown: countingHook,
            )
            .timeout(const Duration(seconds: 10)),
        throwsA(
          isA<WifiExportStateError>().having(
            (error) => error.kind,
            'kind',
            WifiExportErrorKind.cancelled,
          ),
        ),
      );
      expect(throwDevice.connections, 0);
      expect(
        throwEvents.where((event) => event == 'progress:done'),
        isEmpty,
        reason: 'a cancelled transfer never reaches the raw done emission',
      );
      expect(hookCalls, 0, reason: 'the _cancelled throw never calls the hook');

      // 2. continuePendingBatchTo after cancel() with a pending plan: the
      // pre-transfer _throwIfSessionEnded throw.
      const fileId = 1700001002;
      await WifiExportJournalStore().write(
        WifiExportPlan(
          targetDir: _root.exportsDir.path,
          deviceId: 'device-A',
          items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
        ),
      );
      final resumeDevice = await ScriptedWifiDevice.start();
      addTearDown(resumeDevice.close);
      final resumeEvents = <String>[];
      final resumeService = _service(
        _TeardownRecorder(resumeEvents),
        deviceId: 'device-A',
      );
      addTearDown(resumeService.dispose);
      final resumeSub = _recordRawDone(resumeService, resumeEvents);
      addTearDown(resumeSub.cancel);
      await resumeService.cancel();
      await pumpEventQueue();
      await expectLater(
        resumeService
            .continuePendingBatchTo(
              resumeDevice.endpoint,
              useSsl: false,
              beforeTeardown: countingHook,
            )
            .timeout(const Duration(seconds: 10)),
        throwsA(
          isA<WifiExportStateError>().having(
            (error) => error.kind,
            'kind',
            WifiExportErrorKind.cancelled,
          ),
        ),
      );
      expect(resumeDevice.connections, 0);
      expect(
        resumeEvents.where((event) => event == 'progress:done'),
        isEmpty,
        reason: 'a cancelled resume never reaches the raw done emission',
      );
      expect(
        hookCalls,
        0,
        reason: 'the _throwIfSessionEnded throw never calls the hook',
      );
      final pendingPlan = await WifiExportJournalStore().load();
      expect(
        pendingPlan?.remainingCount,
        1,
        reason: 'the cancelled resume leaves the pending plan on disk',
      );
    },
  );

  // Guard: a transfer whose file head never arrives and is cancelled
  // throws inside the try body after the session ended; the ended-catch
  // return yields the saved paths without a raw done emission or hook call.
  test('a transfer cancelled while waiting for the file head returns empty without calling the hook', () async {
    const fileId = 1700001101;
    final requestSeen = Completer<void>();
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        if (!requestSeen.isCompleted) requestSeen.complete();
        // Deliberately send no head: the cancel wakes the wait and the
        // transfer throws into the ended-catch return.
      },
    );
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(teardown);
    addTearDown(service.dispose);
    final progressSub = _recordRawDone(service, events);
    addTearDown(progressSub.cancel);

    var hookCalls = 0;
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [_entry(fileId)],
      useSsl: false,
      beforeTeardown: (committed) async {
        hookCalls++;
      },
    );
    await requestSeen.future.timeout(const Duration(seconds: 10));
    await service.cancel();
    final paths = await transfer.timeout(const Duration(seconds: 10));
    await pumpEventQueue();

    expect(
      paths,
      isEmpty,
      reason: 'the ended-catch return yields only the saved paths',
    );
    expect(device.connections, 1);
    expect(
      events.where((event) => event == 'progress:done'),
      isEmpty,
      reason: 'a cancelled transfer never reaches the raw done emission',
    );
    expect(hookCalls, 0, reason: 'the ended-catch return never calls the hook');
    expect(teardown.reconnectCalls, 1);
    expect(teardown.closeWifiCalls, 1);
    expect(service.current.phase, ExportPhase.idle);
  });

  // Guard: a cancel that lands after the last file was committed (the
  // post-file settle delay) returns the saved paths from a cancel return
  // without a raw done emission or hook call.
  test('a cancel after the last file was saved returns saved paths without calling the hook', () async {
    const fileId = 1700001201;
    final path = _root.exportPath(fileId);
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final events = <String>[];
    final teardown = _TeardownRecorder(events);
    final service = _service(teardown);
    addTearDown(service.dispose);
    final progressSub = _recordRawDone(service, events);
    addTearDown(progressSub.cancel);

    var hookCalls = 0;
    final cancelRequested = Completer<void>();
    final cancelSettled = Completer<void>();
    final progress = service.progress.listen((p) {
      if (p.phase == ExportPhase.transferring &&
          p.savedPaths.isNotEmpty &&
          !cancelRequested.isCompleted) {
        cancelRequested.complete();
        unawaited(
          service.cancel().then((_) {
            if (!cancelSettled.isCompleted) cancelSettled.complete();
          }),
        );
      }
    });
    addTearDown(progress.cancel);

    final paths = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [_entry(fileId)],
          useSsl: false,
          beforeTeardown: (committed) async {
            hookCalls++;
          },
        )
        .timeout(const Duration(seconds: 10));
    if (cancelRequested.isCompleted) {
      await cancelSettled.future.timeout(const Duration(seconds: 5));
    }
    await pumpEventQueue();

    expect(
      cancelRequested.isCompleted,
      isTrue,
      reason: 'the saved-file progress event triggered the cancel',
    );
    expect(paths, [
      path,
    ], reason: 'the cancel return yields the already saved paths');
    expect(
      events.where((event) => event == 'progress:done'),
      isEmpty,
      reason: 'a cancelled transfer never reaches the raw done emission',
    );
    expect(hookCalls, 0, reason: 'the cancel return never calls the hook');
    expect(teardown.reconnectCalls, 1);
    expect(teardown.closeWifiCalls, 1);
  });
}
