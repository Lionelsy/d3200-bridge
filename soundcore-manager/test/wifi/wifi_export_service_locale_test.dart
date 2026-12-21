// Wi-Fi export service progress/error copy follows the active locale:
// SoftAP setup, join guidance, transfer failures and cancellation render in
// zh with legacy bytes and in en from the generated catalog without CJK.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');
late AppTestRoot _root;

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _pump() => pumpEventQueue(times: 30);

class _FakeBlePackets {
  _FakeBlePackets({this.reply = true, this.reject = false});

  bool reply;
  final bool reject;
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;
  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    if (frame.length < 7) return;
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    if (!reply || _controller.isClosed) return;
    _controller.add(_wifiConfigReply(success: !reject));
  }
}

DecodedPacket _wifiConfigReply({required bool success}) {
  final raw = Uint8List(17);
  final status = success ? 0x01 : 0x00;
  raw[4] = status;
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
    statusByte: status,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

WifiExportService _service(_FakeBlePackets ble) {
  final service = WifiExportService(
    blePackets: ble.stream,
    bleWrite: ble.write,
    fileDoneGrace: Duration.zero,
  );
  addTearDown(service.dispose);
  return service;
}

Future<WifiEndpoint> _open(
  WifiExportService service, {
  required String ssid,
  Duration timeout = const Duration(seconds: 2),
  Duration startupDelay = Duration.zero,
  Future<void> Function()? onConfigured,
}) => service.openSoftAp(
  ssid: ssid,
  password: 'pw-locale',
  timeout: timeout,
  startupDelay: startupDelay,
  onConfigured: onConfigured,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('wifi_export_locale_');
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

  test('zh SoftAP setup keeps the legacy progress copy', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final service = _service(ble);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final endpoint = await _open(service, ssid: 'WiFi-locale-zh');
    await _pump();
    expect(endpoint.ip, '192.168.4.1');
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.message, '设备热点已就绪，请加入「WiFi-locale-zh」');
    final messages = events.map((event) => event.message).toList();
    expect(messages, contains('正在开启设备 SoftAP…'));
    expect(messages, contains('设备热点启动中…'));
    expect(messages, contains('设备热点已就绪，请加入「WiFi-locale-zh」'));
    expect(messages, contains(zh.wifiProgressOpeningSoftAp));
    expect(messages, contains(zh.wifiProgressStartingHotspot));
    expect(messages, contains(zh.wifiProgressJoinHotspot('WiFi-locale-zh')));
  });

  test('en SoftAP setup uses generated progress copy and snapshots stay put',
      () async {
    AppL10n.apply(const Locale('en'));
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final service = _service(ble);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final endpoint = await _open(service, ssid: 'WiFi-locale-en');
    await _pump();
    expect(endpoint.ip, '192.168.4.1');
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.message, en.wifiProgressJoinHotspot('WiFi-locale-en'));
    expect(service.current.message, contains('“WiFi-locale-en”'));
    expect(_cjk.hasMatch(service.current.message), isFalse);

    final messages = events.map((event) => event.message).toList();
    expect(messages, contains(en.wifiProgressOpeningSoftAp));
    expect(messages, contains(en.wifiProgressStartingHotspot));
    expect(messages, contains(en.wifiProgressJoinHotspot('WiFi-locale-en')));
    expect(messages, isNot(contains('正在开启设备 SoftAP…')));
    expect(messages, isNot(contains('设备热点启动中…')));
    expect(messages, isNot(contains('设备热点已就绪，请加入「WiFi-locale-en」')));
    for (final message in messages) {
      expect(_cjk.hasMatch(message), isFalse, reason: message);
    }

    final enMessage = service.current.message;
    AppL10n.apply(const Locale('zh'));
    expect(service.current.message, enMessage);
    expect(service.current.message, isNot(zh.wifiProgressJoinHotspot('WiFi-locale-en')));
  });

  test('SoftAP timeout progress and thrown copy localize in zh and en',
      () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final ble = _FakeBlePackets(reply: false);
      addTearDown(ble.dispose);
      final service = _service(ble);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      await expectLater(
        _open(
          service,
          ssid: 'WiFi-timeout-${locale.languageCode}',
          timeout: const Duration(milliseconds: 20),
        ),
        throwsA(
          isA<WifiExportFailure>().having(
            (error) => error.message,
            'message',
            l.wifiErrorSoftApTimeout,
          ),
        ),
      );
      await _pump();
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.message, l.wifiProgressHotspotTimeout);
      expect(service.current.error, l.wifiErrorSoftApTimeout);
      final messages = events.map((event) => event.message).toList();
      expect(messages, contains(l.wifiProgressHotspotTimeout));
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(service.current.message), isFalse);
        expect(_cjk.hasMatch(service.current.error!), isFalse);
        expect(messages, isNot(contains(zh.wifiProgressHotspotTimeout)));
        expect(messages, isNot(contains(zh.wifiProgressOpeningSoftAp)));
      }
    }
  });

  test('device rejection classifies to the current locale', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final ble = _FakeBlePackets(reject: true);
      addTearDown(ble.dispose);
      final service = _service(ble);
      Object? caught;
      try {
        await _open(service, ssid: 'WiFi-reject-${locale.languageCode}');
      } catch (error) {
        caught = error;
      }
      expect(caught, isA<StateError>());
      final text = wifiExportErrorText(caught);
      expect(text, l.wifiErrorRejected);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(text), isFalse);
      }
    }
  });

  test('transfer failures localize progress, status and error copy', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      await _clearRoot();
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = _service(ble);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);
      final rejecting = await startRejectingHttpServer();
      addTearDown(rejecting.close);
      final endpoint = rejecting.endpoint;
      const fileId = 1783920001;

      await expectLater(
        service
            .transferFiles(
              endpoint: endpoint,
              files: [
                OfflineFileEntry(fileId: fileId, sizeBytes: 20),
              ],
              useSsl: false,
            )
            .timeout(const Duration(seconds: 15)),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('WebSocket connect failed'),
          ),
        ),
      );
      await _pump();
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.message, l.statusExportFailed);
      expect(service.current.error, l.wifiErrorWebSocket);
      final messages = events.map((event) => event.message).toList();
      expect(
        messages,
        contains(l.wifiProgressConnectingWs(endpoint.displayEndpoint)),
      );
      expect(
        messages,
        contains(l.wifiProgressConnectingWsAttempt(endpoint.displayEndpoint, 1)),
      );
      if (locale.languageCode == 'en') {
        for (final message in messages) {
          expect(_cjk.hasMatch(message), isFalse, reason: message);
        }
        expect(_cjk.hasMatch(service.current.message), isFalse);
        expect(_cjk.hasMatch(service.current.error!), isFalse);
        expect(service.current.message, isNot(zh.statusExportFailed));
        expect(service.current.error, isNot(zh.wifiErrorWebSocket));
        expect(
          messages,
          isNot(contains(zh.wifiProgressConnectingWs(endpoint.displayEndpoint))),
        );
      }
    }
  });

  test('cancellation message and thrown StateError follow the locale',
      () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = _service(ble);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);
      final configured = Completer<void>();

      final future = _open(
        service,
        ssid: 'WiFi-cancel-${locale.languageCode}',
        startupDelay: const Duration(seconds: 5),
        onConfigured: () async {
          if (!configured.isCompleted) configured.complete();
        },
      );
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
      await configured.future.timeout(const Duration(seconds: 2));
      await service.cancel();
      await expectation;
      await _pump();
      expect(events.last.phase, ExportPhase.idle);
      expect(events.last.message, l.statusExportCancelled);
      expect(service.current.phase, ExportPhase.idle);
      expect(service.current.message, l.statusExportCancelled);
      if (locale.languageCode == 'en') {
        for (final event in events) {
          expect(_cjk.hasMatch(event.message), isFalse, reason: event.message);
        }
        expect(service.current.message, isNot(zh.statusExportCancelled));
      }
    }
  });
}
