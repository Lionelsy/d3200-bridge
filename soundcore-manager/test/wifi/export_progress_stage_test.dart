// Structured Wi-Fi export progress: `WifiAutoJoinStage`, `verifyingIntegrity`,
// copyWith clearing semantics, and controller notification edges for both
// structured fields.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';

late AppTestRoot _root;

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

Future<void> _pumpEvents() => pumpEventQueue(times: 30);

class _StageJoiner implements WifiAutoJoiner {
  _StageJoiner({this.canAutoJoinHandler, this.joinHandler});

  Future<bool> Function()? canAutoJoinHandler;
  Future<WifiAutoJoinStatus> Function(String ssid, String password)?
      joinHandler;
  int joinCalls = 0;
  int restoreCalls = 0;

  @override
  Future<bool> get canAutoJoin {
    final handler = canAutoJoinHandler;
    if (handler == null) return Future.value(true);
    return handler();
  }

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) {
    joinCalls++;
    final handler = joinHandler;
    if (handler == null) return Future.value(WifiAutoJoinStatus.joined);
    return handler(ssid, password);
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    restoreCalls++;
    return WifiRestoreResult.restored;
  }

  @override
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async => const WifiPrepareResult.unknown();

  @override
  Future<WifiLeaveResult> leave({
    Future<bool> Function()? isOnHotspot,
  }) async => WifiLeaveResult.left;

  @override
  Future<void> clearSession() async {}

  @override
  Future<void> leaveForShutdown() async {}

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async => const WifiRecoveryResult(WifiRecoveryOutcome.none);
}

class _StageBlePackets {
  static const int replyPort = 4433;

  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;

  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    if (frame.length < 7) return;
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    if (!_controller.isClosed) {
      _controller.add(_stageWifiConfigReply(success: true));
    }
  }
}

DecodedPacket _stageWifiConfigReply({required bool success}) {
  final raw = Uint8List(17);
  final status = success ? 0x01 : 0x00;
  raw[4] = status;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = _StageBlePackets.replyPort & 0xFF;
  raw[14] = (_StageBlePackets.replyPort >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: status,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

class _StageFailingJournalStore extends WifiExportJournalStore {
  @override
  Future<WifiExportPlan?> load() async {
    throw StateError('journal read failed');
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    throw StateError('journal write failed');
  }

  @override
  Future<void> clear() async {
    throw StateError('journal clear failed');
  }
}

class _StageLoopbackDevice {
  _StageLoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  bool _closed = false;

  static Future<_StageLoopbackDevice> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _StageLoopbackDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) {
      unawaited(() async {
        try {
          final ws = await WebSocketTransformer.upgrade(request);
          device._sockets.add(ws);
          ws.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _stageRequestFileId(message);
              if (fileId == null) return;
              ws.add(
                _stageRxFrame(0x1A, 0x07, _stageShortHeadPayload(fileId, 166)),
              );
              ws.add(_stageRxFrame(0x1A, 0x08, _stagePlainSlicePayload(0)));
              ws.add(_stageRxFrame(0x1A, 0x0A, const []));
            },
            onError: (Object _) {},
            cancelOnError: false,
          );
        } catch (_) {
          // The peer may close before the upgrade completes.
        }
      }());
    });
    return device;
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets) {
      try {
        await socket.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

int? _stageRequestFileId(String message) {
  final cleaned = message.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (cleaned.length != 36) return null;
  final bytes = <int>[
    for (var i = 0; i < 18; i++)
      int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  if (bytes[5] != 0x1A || bytes[6] != 0x07) return null;
  return bytes[13] | (bytes[14] << 8) | (bytes[15] << 16) | (bytes[16] << 24);
}

Uint8List _stageRxFrame(int cmdType, int cmdId, List<int> payload) {
  final totalLength = 10 + payload.length;
  final bytes = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    0x01,
    cmdType,
    cmdId,
    totalLength & 0xFF,
    (totalLength >> 8) & 0xFF,
    ...payload,
  ];
  var sum = 0;
  for (final b in bytes) {
    sum = (sum + (b & 0xFF)) & 0xFF;
  }
  bytes.add(sum);
  return Uint8List.fromList(bytes);
}

Uint8List _stageShortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _stageWriteU32(payload, 0, fileId);
  _stageWriteU32(payload, 4, fileSize);
  return payload;
}

Uint8List _stagePlainSlicePayload(int seq) {
  final payload = Uint8List(166);
  _stageWriteU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = 0xbc;
  payload.fillRange(6, 166, seq + 1);
  return payload;
}

void _stageWriteU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

WifiExportService _stageService({
  required _StageBlePackets ble,
  required _StageJoiner joiner,
  WifiExportJournalStore? journal,
}) => WifiExportService(
  blePackets: ble.stream,
  bleWrite: ble.write,
  journal: journal,
  autoJoiner: joiner,
  autoJoinHotspot: true,
  autoJoinTimeout: const Duration(seconds: 2),
  autoJoinCapabilityTimeout: const Duration(seconds: 2),
  autoJoinRestoreTimeout: const Duration(seconds: 2),
  fileDoneGrace: Duration.zero,
);

Future<WifiEndpoint> _stageOpen(
  WifiExportService service, {
  required String ssid,
  Duration timeout = const Duration(seconds: 2),
  Duration startupDelay = Duration.zero,
  Future<void> Function()? onConfigured,
}) => service.openSoftAp(
  ssid: ssid,
  password: 'pw-stage-test',
  timeout: timeout,
  startupDelay: startupDelay,
  onConfigured: onConfigured,
);

final _endpoint = WifiEndpoint(
  ssid: 'WiFi-test',
  password: '12345678',
  ip: '192.168.4.1',
  port: 4433,
);

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final _progress = StreamController<ExportProgress>.broadcast();

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;

  void emit(ExportProgress p) {
    if (!_progress.isClosed) _progress.add(p);
  }

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {
    await _progress.close();
  }
}

class _FakeBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {}
}

class _QuietController extends RecorderController {
  _QuietController({
    required DateTime Function() clock,
    required WifiExportService wifi,
    required BleService ble,
  }) : super(loadPersistedState: false, clock: clock, wifi: wifi, ble: ble);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));

  setUpAll(() async {
    _root = await installAppTestRoot('export_progress_stage_');
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
    HttpOverrides.global = null;
  });

  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test('WifiAutoJoinStage has stable semantic values', () {
    expect(
      WifiAutoJoinStage.values.map((stage) => stage.name).toList(),
      const [
        'starting',
        'joining',
        'connected',
        'leaving',
        'restoring',
        'restored',
        'left',
        'attention',
      ],
    );
  });

  test('ExportProgress defaults and fields are structured', () {
    const base = ExportProgress();
    expect(base.phase, ExportPhase.idle);
    expect(base.autoJoinStage, isNull);
    expect(base.verifyingIntegrity, isFalse);

    const withStage = ExportProgress(
      phase: ExportPhase.awaitJoin,
      autoJoinStage: WifiAutoJoinStage.joining,
      verifyingIntegrity: true,
    );
    expect(withStage.autoJoinStage, WifiAutoJoinStage.joining);
    expect(withStage.verifyingIntegrity, isTrue);

    for (final stage in WifiAutoJoinStage.values) {
      expect(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          autoJoinStage: stage,
        ).autoJoinStage,
        stage,
      );
    }
  });

  test('copyWith preserves, overrides and clears autoJoinStage and '
      'verifyingIntegrity', () {
    const base = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: 'm',
      autoJoinStage: WifiAutoJoinStage.starting,
      verifyingIntegrity: true,
    );

    final preserved = base.copyWith(phase: ExportPhase.transferring);
    expect(preserved.phase, ExportPhase.transferring);
    expect(preserved.autoJoinStage, WifiAutoJoinStage.starting);
    expect(preserved.verifyingIntegrity, isTrue);

    final overridden = base.copyWith(
      autoJoinStage: WifiAutoJoinStage.connected,
      verifyingIntegrity: false,
    );
    expect(overridden.autoJoinStage, WifiAutoJoinStage.connected);
    expect(overridden.verifyingIntegrity, isFalse);

    final cleared = base.copyWith(
      autoJoinStage: WifiAutoJoinStage.joining,
      clearAutoJoinStage: true,
    );
    expect(
      cleared.autoJoinStage,
      isNull,
      reason: 'clearAutoJoinStage must win over a supplied stage',
    );
    expect(cleared.verifyingIntegrity, isTrue);

    final clearedAndReset = base.copyWith(
      clearAutoJoinStage: true,
      verifyingIntegrity: false,
    );
    expect(clearedAndReset.autoJoinStage, isNull);
    expect(clearedAndReset.verifyingIntegrity, isFalse);

    final stageFromNull = const ExportProgress().copyWith(
      autoJoinStage: WifiAutoJoinStage.joining,
    );
    expect(stageFromNull.autoJoinStage, WifiAutoJoinStage.joining);
  });

  testWidgets(
    'autoJoinStage and verifyingIntegrity changes are immediate notify edges',
    (tester) async {
      var now = DateTime.utc(2026, 11, 22, 12);
      final wifi = _FakeWifi();
      final ble = _FakeBle();
      final c = _QuietController(clock: () => now, wifi: wifi, ble: ble);
      addTearDown(() async {
        c.dispose();
        await wifi.dispose();
        await ble.dispose();
      });
      await tester.pump();
      var notifies = 0;
      c.addListener(() => notifies++);

      const base = ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: 'auto join',
        endpoint: null,
      );
      final withEndpoint = ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: 'auto join',
        ssid: 'WiFi-test',
        password: '12345678',
        endpoint: _endpoint,
        autoJoinStage: WifiAutoJoinStage.starting,
      );
      wifi.emit(withEndpoint);
      await tester.pump();
      expect(notifies, 1, reason: 'leading progress notify');
      expect(c.exportProgress.autoJoinStage, WifiAutoJoinStage.starting);
      expect(c.debugWifiProgressNotifyTimerPending, isTrue);

      now = now.add(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 10));
      wifi.emit(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: 'auto join',
          ssid: 'WiFi-test',
          password: '12345678',
          endpoint: _endpoint,
          autoJoinStage: WifiAutoJoinStage.joining,
        ),
      );
      await tester.pump();
      expect(
        notifies,
        2,
        reason: 'an autoJoinStage change must notify immediately',
      );
      expect(c.exportProgress.autoJoinStage, WifiAutoJoinStage.joining);
      expect(c.debugWifiProgressNotifyTimerPending, isFalse);

      wifi.emit(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: 'auto join',
          ssid: 'WiFi-test',
          password: '12345678',
          endpoint: _endpoint,
          autoJoinStage: WifiAutoJoinStage.joining,
          verifyingIntegrity: true,
        ),
      );
      await tester.pump();
      expect(
        notifies,
        3,
        reason: 'a verifyingIntegrity change must notify immediately',
      );
      expect(c.exportProgress.verifyingIntegrity, isTrue);

      // A phase change is an edge; a following byte-only update with the
      // same structured fields stays throttled.
      wifi.emit(
        ExportProgress(
          phase: ExportPhase.transferring,
          message: base.message,
          ssid: 'WiFi-test',
          password: '12345678',
          endpoint: _endpoint,
          autoJoinStage: WifiAutoJoinStage.joining,
          verifyingIntegrity: false,
          bytesReceived: 160,
          bytesExpected: 8000,
        ),
      );
      await tester.pump();
      expect(notifies, 4, reason: 'phase change notifies immediately');
      expect(c.exportProgress.verifyingIntegrity, isFalse);

      now = now.add(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 10));
      wifi.emit(
        ExportProgress(
          phase: ExportPhase.transferring,
          message: base.message,
          ssid: 'WiFi-test',
          password: '12345678',
          endpoint: _endpoint,
          autoJoinStage: WifiAutoJoinStage.joining,
          verifyingIntegrity: false,
          bytesReceived: 320,
          bytesExpected: 8000,
        ),
      );
      await tester.pump();
      expect(notifies, 4, reason: 'byte-only progress is coalesced');
      expect(c.debugWifiProgressNotifyTimerPending, isTrue);

      await tester.pump(const Duration(milliseconds: 300));
      expect(notifies, 5, reason: 'the trailing tick publishes the latest bytes');
      expect(c.exportProgress.bytesReceived, 320);
    },
  );

  test('openSoftAp publishes starting, joining and connected stages',
      () async {
    await _clearRoot();
    final ble = _StageBlePackets();
    addTearDown(ble.dispose);
    final joinGate = Completer<WifiAutoJoinStatus>();
    final joiner = _StageJoiner(
      joinHandler: (ssid, password) => joinGate.future,
    );
    final service = _stageService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final future = _stageOpen(service, ssid: 'WiFi-stage-join');
    await _waitUntil(
      () => events.any((e) => e.autoJoinStage == WifiAutoJoinStage.joining),
      reason: 'auto-join enters the joining stage',
    );

    final starting = events
        .where((e) => e.autoJoinStage == WifiAutoJoinStage.starting)
        .toList();
    final joining = events
        .where((e) => e.autoJoinStage == WifiAutoJoinStage.joining)
        .toList();
    expect(starting, isNotEmpty);
    expect(joining, isNotEmpty);
    expect(
      starting.every(
        (e) =>
            e.phase == ExportPhase.awaitJoin &&
            !e.verifyingIntegrity &&
            e.message == zh.wifiProgressStartingHotspot,
      ),
      isTrue,
    );
    expect(
      joining.every(
        (e) =>
            e.phase == ExportPhase.awaitJoin &&
            !e.verifyingIntegrity &&
            e.message == zh.wifiProgressAutoJoining('WiFi-stage-join'),
      ),
      isTrue,
    );
    expect(
      events.indexOf(starting.first),
      lessThan(events.indexOf(joining.first)),
    );
    expect(service.current.autoJoinStage, WifiAutoJoinStage.joining);

    joinGate.complete(WifiAutoJoinStatus.joined);
    final ep = await future;
    await _pumpEvents();
    expect(ep.ip, '192.168.4.1');
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.autoJoinStage, WifiAutoJoinStage.connected);
    expect(service.current.message, zh.wifiProgressAutoJoined('WiFi-stage-join'));
    expect(service.current.verifyingIntegrity, isFalse);

    final connected = events
        .where((e) => e.autoJoinStage == WifiAutoJoinStage.connected)
        .toList();
    expect(connected, hasLength(1));
    expect(connected.single.phase, ExportPhase.awaitJoin);
    expect(connected.single.verifyingIntegrity, isFalse);
    expect(
      events.indexOf(joining.last),
      lessThan(events.indexOf(connected.single)),
    );
  });

  test('manual joinable prompt and hotspot timeout clear the stage',
      () async {
    await _clearRoot();
    final ble = _StageBlePackets();
    addTearDown(ble.dispose);
    final joiner = _StageJoiner(canAutoJoinHandler: () async => false);
    final service = _stageService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final ep = await _stageOpen(service, ssid: 'WiFi-stage-manual');
    await _pumpEvents();
    expect(ep.ip, '192.168.4.1');
    expect(
      events.any((e) => e.autoJoinStage == WifiAutoJoinStage.starting),
      isTrue,
    );
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.autoJoinStage, isNull);
    expect(
      service.current.message,
      zh.wifiProgressJoinHotspot('WiFi-stage-manual'),
    );
    expect(service.current.verifyingIntegrity, isFalse);
    expect(events.last.phase, ExportPhase.awaitJoin);
    expect(events.last.autoJoinStage, isNull);
    expect(events.last.verifyingIntegrity, isFalse);

    final silentBle = _StageBlePackets();
    addTearDown(silentBle.dispose);
    final timingOut = WifiExportService(
      blePackets: silentBle.stream,
      bleWrite: (_) async {},
      autoJoinHotspot: false,
      fileDoneGrace: Duration.zero,
    );
    addTearDown(timingOut.dispose);
    final timeoutEvents = <ExportProgress>[];
    final timeoutSub = timingOut.progress.listen(timeoutEvents.add);
    addTearDown(timeoutSub.cancel);

    await expectLater(
      _stageOpen(
        timingOut,
        ssid: 'WiFi-stage-timeout',
        timeout: const Duration(milliseconds: 50),
      ),
      throwsA(isA<WifiExportFailure>()),
    ).timeout(const Duration(seconds: 3));
    await _pumpEvents();
    expect(timingOut.current.phase, ExportPhase.error);
    expect(timingOut.current.autoJoinStage, isNull);
    expect(timingOut.current.verifyingIntegrity, isFalse);
    expect(timingOut.current.message, zh.wifiProgressHotspotTimeout);
    expect(timeoutEvents.last.phase, ExportPhase.error);
    expect(timeoutEvents.last.autoJoinStage, isNull);
  });

  test('cancel clears the auto-join stage on the idle snapshot', () async {
    await _clearRoot();
    final ble = _StageBlePackets();
    addTearDown(ble.dispose);
    final joiner = _StageJoiner();
    final service = _stageService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final started = Completer<void>();
    final future = _stageOpen(
      service,
      ssid: 'WiFi-stage-cancel',
      startupDelay: const Duration(seconds: 5),
      onConfigured: () async {
        if (!started.isCompleted) started.complete();
      },
    );
    final expectation = expectLater(future, throwsA(isA<StateError>()));
    await started.future.timeout(const Duration(seconds: 2));
    await service.cancel();
    await expectation.timeout(const Duration(seconds: 2));
    await _pumpEvents();

    expect(joiner.joinCalls, 0);
    expect(service.current.phase, ExportPhase.idle);
    expect(service.current.autoJoinStage, isNull);
    expect(service.current.verifyingIntegrity, isFalse);
    expect(service.current.message, zh.statusExportCancelled);
    expect(events.last.phase, ExportPhase.idle);
    expect(events.last.autoJoinStage, isNull);
  });

  test('transferFiles connecting, done and error snapshots clear the stage',
      () async {
    await _clearRoot();
    final ble = _StageBlePackets();
    addTearDown(ble.dispose);
    final joiner = _StageJoiner();
    final service = _stageService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final ep = await _stageOpen(service, ssid: 'WiFi-stage-transfer');
    await _pumpEvents();
    expect(ep.ip, '192.168.4.1');
    expect(service.current.autoJoinStage, WifiAutoJoinStage.connected);
    final connectedIndex = events.lastIndexWhere(
      (e) => e.autoJoinStage == WifiAutoJoinStage.connected,
    );
    expect(connectedIndex, isNot(-1));

    final device = await _StageLoopbackDevice.start();
    addTearDown(device.close);
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: 1713100001, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    await _pumpEvents();
    expect(saved, [_root.exportPath(1713100001)]);
    expect(service.current.phase, ExportPhase.done);
    expect(service.current.autoJoinStage, WifiAutoJoinStage.restored);
    expect(service.current.verifyingIntegrity, isFalse);

    final afterConnected = events.sublist(connectedIndex + 1);
    final connecting = afterConnected
        .where((e) => e.phase == ExportPhase.connectingWs)
        .toList();
    final leaving = afterConnected
        .where((e) => e.phase == ExportPhase.leaving)
        .toList();
    final done = afterConnected.where((e) => e.phase == ExportPhase.done).toList();
    expect(connecting, isNotEmpty);
    expect(
      connecting.every(
        (e) => e.autoJoinStage == null && !e.verifyingIntegrity,
      ),
      isTrue,
    );
    expect(leaving, isNotEmpty);
    expect(
      leaving.first.autoJoinStage,
      WifiAutoJoinStage.leaving,
    );
    expect(
      leaving.any((e) => e.autoJoinStage == WifiAutoJoinStage.restoring),
      isTrue,
    );
    expect(done, isNotEmpty);
    expect(
      done.every((e) => !e.verifyingIntegrity),
      isTrue,
    );
    expect(
      done.last.autoJoinStage,
      WifiAutoJoinStage.restored,
      reason: 'the final done snapshot carries the network outcome after L + R',
    );
    expect(
      events.indexOf(leaving.last),
      lessThan(events.indexOf(done.last)),
    );

    final failureBle = _StageBlePackets();
    addTearDown(failureBle.dispose);
    final failingJoiner = _StageJoiner();
    final failing = _stageService(
      ble: failureBle,
      joiner: failingJoiner,
      journal: _StageFailingJournalStore(),
    );
    addTearDown(failing.dispose);
    final failureEvents = <ExportProgress>[];
    final failureSub = failing.progress.listen(failureEvents.add);
    addTearDown(failureSub.cancel);

    final failingEp = await _stageOpen(failing, ssid: 'WiFi-stage-error');
    await _pumpEvents();
    expect(failing.current.autoJoinStage, WifiAutoJoinStage.connected);
    expect(failingEp.ip, '192.168.4.1');

    await expectLater(
      failing.transferFiles(
        endpoint: failingEp,
        files: [OfflineFileEntry(fileId: 1713100002, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(isA<WifiExportFailure>()),
    ).timeout(const Duration(seconds: 5));
    await _pumpEvents();
    expect(failing.current.phase, ExportPhase.error);
    expect(failing.current.autoJoinStage, isNull);
    expect(failing.current.verifyingIntegrity, isFalse);
    final failureConnecting = failureEvents
        .where((e) => e.phase == ExportPhase.connectingWs)
        .toList();
    final failureErrors = failureEvents
        .where((e) => e.phase == ExportPhase.error)
        .toList();
    expect(failureConnecting, isNotEmpty);
    expect(
      failureConnecting.every(
        (e) => e.autoJoinStage == null && !e.verifyingIntegrity,
      ),
      isTrue,
    );
    expect(failureErrors, isNotEmpty);
    expect(
      failureErrors.every(
        (e) => e.autoJoinStage == null && !e.verifyingIntegrity,
      ),
      isTrue,
    );
  });
}
