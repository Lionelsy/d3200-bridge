// Automatic hotspot join progress and cancellation copy follow the active
// locale in zh (legacy bytes) and en (generated catalog, no CJK) while the
// structured autoJoinStage transitions stay unchanged.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');
late AppTestRoot _root;

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _pump() => pumpEventQueue(times: 30);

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

class _FakeJoiner implements WifiAutoJoiner {
  _FakeJoiner({this.canAutoJoinHandler, this.joinHandler});

  Future<bool> Function()? canAutoJoinHandler;
  Future<WifiAutoJoinStatus> Function(String ssid, String password)?
      joinHandler;
  int canAutoJoinCalls = 0;
  int joinCalls = 0;

  @override
  Future<bool> get canAutoJoin {
    canAutoJoinCalls++;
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
  }) async => WifiRestoreResult.restored;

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

class _FakeBlePackets {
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
      _controller.add(_wifiConfigReply());
    }
  }
}

DecodedPacket _wifiConfigReply() {
  final raw = Uint8List(17);
  raw[4] = 0x01;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = 4433 & 0xFF;
  raw[14] = (4433 >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: 0x01,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

WifiExportService _service(_FakeBlePackets ble, _FakeJoiner joiner) {
  final service = WifiExportService(
    blePackets: ble.stream,
    bleWrite: ble.write,
    autoJoiner: joiner,
    autoJoinHotspot: true,
    autoJoinTimeout: const Duration(seconds: 2),
    autoJoinCapabilityTimeout: const Duration(seconds: 2),
    autoJoinRestoreTimeout: const Duration(seconds: 2),
    fileDoneGrace: Duration.zero,
  );
  addTearDown(service.dispose);
  return service;
}

Future<WifiEndpoint> _open(
  WifiExportService service, {
  required String ssid,
  Duration startupDelay = Duration.zero,
  Future<void> Function()? onConfigured,
}) => service.openSoftAp(
  ssid: ssid,
  password: 'pw-auto-locale',
  timeout: const Duration(seconds: 2),
  startupDelay: startupDelay,
  onConfigured: onConfigured,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('wifi_auto_join_locale_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    HttpOverrides.global = null;
    await _clearRoot();
  });

  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh auto join keeps legacy messages and stage transitions', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = _service(ble, joiner);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final endpoint = await _open(service, ssid: 'WiFi-auto-zh');
    await _pump();
    expect(endpoint.ip, '192.168.4.1');
    expect(joiner.canAutoJoinCalls, 1);
    expect(joiner.joinCalls, 1);
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.message, '已连接设备热点「WiFi-auto-zh」');
    expect(service.current.autoJoinStage, WifiAutoJoinStage.connected);

    final messages = events.map((event) => event.message).toList();
    expect(messages, contains('设备热点启动中…'));
    expect(messages, contains('正在自动连接设备热点「WiFi-auto-zh」…'));
    expect(messages, contains('已连接设备热点「WiFi-auto-zh」'));
    final stages = events
        .map((event) => event.autoJoinStage)
        .whereType<WifiAutoJoinStage>()
        .toList();
    expect(
      stages,
      [WifiAutoJoinStage.starting, WifiAutoJoinStage.joining, WifiAutoJoinStage.connected],
    );
  });

  test('en auto join uses generated messages and stage transitions', () async {
    AppL10n.apply(const Locale('en'));
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = _service(ble, joiner);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final endpoint = await _open(service, ssid: 'WiFi-auto-en');
    await _pump();
    expect(endpoint.ip, '192.168.4.1');
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.message, en.wifiProgressAutoJoined('WiFi-auto-en'));
    expect(service.current.message, contains('“WiFi-auto-en”'));
    expect(service.current.autoJoinStage, WifiAutoJoinStage.connected);
    expect(_cjk.hasMatch(service.current.message), isFalse);

    final messages = events.map((event) => event.message).toList();
    expect(messages, contains(en.wifiProgressStartingHotspot));
    expect(messages, contains(en.wifiProgressAutoJoining('WiFi-auto-en')));
    expect(messages, contains(en.wifiProgressAutoJoined('WiFi-auto-en')));
    expect(messages, isNot(contains('设备热点启动中…')));
    expect(messages, isNot(contains('正在自动连接设备热点「WiFi-auto-en」…')));
    expect(messages, isNot(contains('已连接设备热点「WiFi-auto-en」')));
    for (final message in messages) {
      expect(_cjk.hasMatch(message), isFalse, reason: message);
    }
    final stages = events
        .map((event) => event.autoJoinStage)
        .whereType<WifiAutoJoinStage>()
        .toList();
    expect(
      stages,
      [WifiAutoJoinStage.starting, WifiAutoJoinStage.joining, WifiAutoJoinStage.connected],
    );

    final enMessage = service.current.message;
    AppL10n.apply(const Locale('zh'));
    expect(service.current.message, enMessage);
    expect(service.current.message, isNot(zh.wifiProgressAutoJoined('WiFi-auto-en')));
  });

  test('auto join failure falls back to localized manual guidance', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _FakeJoiner(
        joinHandler: (ssid, password) async => WifiAutoJoinStatus.failed,
      );
      final service = _service(ble, joiner);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);
      final ssid = 'WiFi-failed-${locale.languageCode}';

      final endpoint = await _open(service, ssid: ssid);
      await _pump();
      expect(endpoint.ip, '192.168.4.1');
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.message, l.wifiProgressAutoJoinFailed(ssid));
      expect(service.current.autoJoinStage, isNull);
      expect(service.current.error, isNull);
      final messages = events.map((event) => event.message).toList();
      expect(messages, contains(l.wifiProgressAutoJoining(ssid)));
      expect(messages, contains(l.wifiProgressAutoJoinFailed(ssid)));
      expect(messages, isNot(contains(l.wifiProgressAutoJoined(ssid))));
      if (locale.languageCode == 'en') {
        expect(service.current.message, contains('Join “$ssid” manually.'));
        expect(_cjk.hasMatch(service.current.message), isFalse);
        for (final message in messages) {
          expect(_cjk.hasMatch(message), isFalse, reason: message);
        }
        expect(
          service.current.message,
          isNot(zh.wifiProgressAutoJoinFailed(ssid)),
        );
      } else {
        expect(
          service.current.message,
          '未能自动连接设备热点，请手动加入「$ssid」',
        );
      }
    }
  });

  test('cancellation during auto join localizes thrown and progress copy',
      () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final join = Completer<WifiAutoJoinStatus>();
      final joiner = _FakeJoiner(
        canAutoJoinHandler: () async => true,
        joinHandler: (ssid, password) => join.future,
      );
      final service = _service(ble, joiner);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);
      final ssid = 'WiFi-auto-cancel-${locale.languageCode}';

      final future = _open(service, ssid: ssid);
      final expectation = expectLater(
        future,
        throwsA(
          isA<WifiExportStateError>()
              .having((error) => error.kind, 'kind', WifiExportErrorKind.cancelled)
              .having(
                (error) => error.message,
                'message',
                l.wifiErrorExportCancelled,
              ),
        ),
      );
      await _waitUntil(
        () => joiner.joinCalls == 1,
        reason: 'auto join started',
      );
      await service.cancel();
      await expectation;
      await _pump();
      final cancelEvents = events.where(
        (event) => event.phase == ExportPhase.idle,
      );
      expect(cancelEvents, isNotEmpty);
      expect(cancelEvents.last.message, l.statusExportCancelled);
      final messages = events.map((event) => event.message).toList();
      expect(messages, contains(l.wifiProgressAutoJoining(ssid)));
      expect(messages, contains(l.statusExportCancelled));
      if (locale.languageCode == 'en') {
        expect(messages, isNot(contains('正在自动连接设备热点「$ssid」…')));
        for (final message in messages) {
          expect(_cjk.hasMatch(message), isFalse, reason: message);
        }
      } else {
        expect(messages, contains('已取消导出'));
        expect(messages, contains('正在自动连接设备热点「$ssid」…'));
      }
      join.complete(WifiAutoJoinStatus.failed);
      await _pump();
    }
  });
}
