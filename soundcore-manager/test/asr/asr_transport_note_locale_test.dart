// ASR transport caveats are stored as structured kinds and rendered in the
// active locale: a probe in zh followed by a locale switch and `_sessionReady`
// must not mix languages, including auto-downgrade detail text.

import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/asr_fakes.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

class _Harness {
  _Harness(this.service, this.server, this.tap);

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;

  static Future<_Harness> boot({
    required AsrMode mode,
    AsrStreamProbe? streamProbe,
  }) async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final service = AsrService.forTesting(
      settingsLoader: () async => AsrSettings(
        enabled: true,
        baseUrl: server.baseUrl,
        mode: mode,
        timeoutMs: 3000,
      ),
      settingsSaver: (_) async {},
      secretStore: MemoryAsrSecretStore(),
      pcmPort: tap.port,
      streamProbe:
          streamProbe ??
          (Uri uri, {String? bearer, required Duration timeout}) async {},
      wsProbeTimeout: const Duration(seconds: 2),
      logSink: (_) {},
    );
    return _Harness(service, server, tap);
  }

  Future<void> dispose() async {
    await service.dispose();
    await tap.close();
    await server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('batch probe note switches locale and _sessionReady stays single-language',
      () async {
    final h = await _Harness.boot(mode: AsrMode.batch);
    addTearDown(h.dispose);

    final availability = await h.service.probe();
    expect(availability.available, isTrue);
    expect(h.service.health.value, AsrServiceHealth.stopped);
    final zhDetail = h.service.healthDetail.value!;
    final zhExpected = zh.asrHealthReasonsJoin(
      zh.asrHealthAvailable(zh.asrConfigModeBatch),
      zh.asrHealthBatchNote,
    );
    expect(zhDetail, zhExpected);
    expect(zhDetail, contains('ASR 服务可用（批量）'));
    expect(zhDetail, contains('批量模式仅验证连通/鉴权，未验证上传转写'));

    AppL10n.apply(const Locale('en'));
    expect(
      h.service.healthDetail.value,
      zhDetail,
      reason: 'an existing detail snapshot keeps its original language',
    );

    h.service.start();
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.ready,
      reason: 'ready after start',
    );
    final enDetail = h.service.healthDetail.value!;
    final enExpected = en.asrHealthReasonsJoin(
      en.asrHealthReady(en.asrConfigModeBatch),
      en.asrHealthBatchNote,
    );
    expect(enDetail, enExpected);
    expect(enDetail, contains('ASR service is ready (Batch)'));
    expect(enDetail, contains(en.asrHealthBatchNote));
    expect(enDetail, contains('; '));
    expect(enDetail, isNot(contains('；')));
    expect(enDetail, isNot(contains(zh.asrHealthBatchNote)));
    expect(_cjk.hasMatch(enDetail), isFalse, reason: enDetail);
  });

  test('auto downgrade detail is re-rendered in the new locale on start',
      () async {
    final h = await _Harness.boot(
      mode: AsrMode.auto,
      streamProbe: probeAsrWebSocket,
    );
    addTearDown(h.dispose);
    h.server.maxStreamSessions = 0;
    h.server.wsRejectStatus = 503;

    final availability = await h.service.probe();
    expect(availability.available, isTrue);
    expect(h.service.health.value, AsrServiceHealth.stopped);
    final zhDetail = h.service.healthDetail.value!;
    final zhExpected = zh.asrHealthReasonsJoin(
      zh.asrHealthAvailable(zh.asrConfigModeBatch),
      zh.asrHealthStreamDowngraded(zh.asrErrorWsHandshakeHttp(503)),
    );
    expect(zhDetail, zhExpected);
    expect(zhDetail, contains('HTTP 503'));
    expect(zhDetail, contains('已降级为批量'));
    final attempts = h.server.streamAttempts;

    AppL10n.apply(const Locale('en'));
    expect(h.service.healthDetail.value, zhDetail);

    h.service.start();
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.ready,
      reason: 'ready after auto downgrade start',
    );
    final enDetail = h.service.healthDetail.value!;
    final enExpected = en.asrHealthReasonsJoin(
      en.asrHealthReady(en.asrConfigModeBatch),
      en.asrHealthStreamDowngraded(en.asrErrorWsHandshakeHttp(503)),
    );
    expect(enDetail, enExpected);
    expect(enDetail, contains('HTTP 503'));
    expect(enDetail, contains('switched to batch'));
    expect(enDetail, isNot(contains('；')));
    expect(enDetail, isNot(contains('已降级为批量')));
    expect(enDetail, isNot(contains(zh.asrErrorWsHandshakeHttp(503))));
    expect(_cjk.hasMatch(enDetail), isFalse, reason: enDetail);
    expect(
      h.server.streamAttempts,
      attempts,
      reason: 'start reuses the probe downgrade instead of opening a new WS',
    );
  });

  test('stream mode WS failure follows the current locale', () async {
    final h = await _Harness.boot(
      mode: AsrMode.stream,
      streamProbe: probeAsrWebSocket,
    );
    addTearDown(h.dispose);
    h.server.maxStreamSessions = 0;
    h.server.wsRejectStatus = 503;

    AppL10n.apply(const Locale('en'));
    final availability = await h.service.probe();
    expect(availability.available, isFalse);
    final detail = h.service.healthDetail.value!;
    final expected = en.asrHealthWsHandshakeFallback(
      en.asrErrorWsHandshakeHttp(503),
    );
    expect(detail, expected);
    expect(detail, contains('HTTP 503'));
    expect(_cjk.hasMatch(detail), isFalse, reason: detail);
  });
}
