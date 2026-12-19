// ASR 传输错误脱敏专项测试（A 组阻断项）。
//
// 被测约束：WS 握手的非 101 响应体是**不可信输入**，服务端/代理完全可能
// 把请求里的 `Authorization: Bearer sk-…` 原样回显。该 body 只能被丢弃，
// 不得进入：
//   * `AsrTransportException.message`（probe/start/take 的唯一错误来源）；
//   * `AsrService.healthDetail`（设置页副标题）；
//   * take / 重连日志（`soundcore-asr.log`）与 `debugPrint`（stderr）。
//
// 覆盖点：
//   ① `AsrWebSocketConnection.connect` 对 503/401 只报状态码；
//   ② `AsrService.probe`（stream / auto）的 healthDetail 不含 body/Key，
//      但仍给出 HTTP 503 与“改用批量模式”的可执行原因；
//   ③ take 初次握手失败与已建会话掉线后的重连日志都不含 Key；
//   ④ 正常 101 握手仍成功（直连与 probeAsrWebSocket 两条路径）；
//   ⑤ 生产 `AsrService.instance` 的 `soundcore-asr.log` 与 `debugPrint`
//      都不出现回显的 body/Key。
//
// 基础设施复用 `test/support/asr_fakes.dart` 的 FakeAsrServer / FakePcmTap /
// MemoryAsrSecretStore / waitUntil。FakeAsrServer 新增可选的
// `wsRejectBodyBuilder`：服务端把 Authorization 回显进拒绝响应，测试据此
// 证明 Key 确实上过 wire，而客户端只向上暴露状态码。
//
// 时序纪律：不 sleep 赌时序；所有等待都是条件轮询或事件 future。
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

/// The exact key from the ask; the fake server echoes it in the reject body.
const String _echoKey = 'sk-echo-check-1122';

/// A second key so a take-log failure cannot accidentally match the probe
/// key when the tests run in one process.
const String _takeKey = 'sk-take-log-9931';

/// Unique marker proving the body (not just the key) was on the wire.
const String _bodyMarker = 'echo-body-marker-8f3a';

/// Simulates a proxy that reflects the credential in its error response.
String _echoBody(String? authorization) =>
    'upstream refused $_bodyMarker: Authorization: $authorization';

const MethodChannel _keychainChannel = MethodChannel(
  KeychainAsrSecretStore.channelName,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test replaces every HttpClient with a mock that answers 400.
  // These tests need the real loopback fake server.
  HttpOverrides.global = null;

  group('① AsrWebSocketConnection.connect：非 101 只暴露状态码', () {
    test('503 + 回显 Authorization：message 不含 body/Key/Bearer', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.maxStreamSessions = 0;
      server.wsRejectStatus = 503;
      server.wsRejectBodyBuilder = _echoBody;

      final error = await _connectFailure(server, bearer: _echoKey);

      expect(error.kind, AsrTransportFailure.http);
      expect(error.statusCode, 503);
      expect(error.isAuth, isFalse);
      expect(error.message, 'ASR WebSocket 握手返回 HTTP 503');
      expect(error.message, contains('HTTP 503'));
      expect(error.message, isNot(contains('sk-')));
      expect(error.message, isNot(contains('Bearer')));
      expect(error.message, isNot(contains('Authorization')));
      expect(error.message, isNot(contains(_bodyMarker)));
      expect(error.message, isNot(contains('upstream refused')));
      expect(error.toString(), isNot(contains(_echoKey)));
      expect(error.toString(), isNot(contains('Bearer')));
      expect(error.toString(), isNot(contains('Authorization')));
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_echoKey'),
        reason: '服务端确实把 Key 回显到了 wire 上；客户端仍只能拿到状态码',
      );
      expect(server.lastWsRejectBody, contains(_bodyMarker));
      expect(server.streamAttempts, 1, reason: '503 不是鉴权失败，但直连不重试');
    });

    test('401 + 回显 Authorization：auth 分类、message 仍只含状态码', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.maxStreamSessions = 0;
      server.wsRejectStatus = 401;
      server.wsRejectBodyBuilder = _echoBody;

      final error = await _connectFailure(server, bearer: _echoKey);

      expect(error.kind, AsrTransportFailure.auth);
      expect(error.isAuth, isTrue);
      expect(error.statusCode, 401);
      expect(error.message, 'ASR WebSocket 握手返回 HTTP 401');
      expect(error.message, isNot(contains('sk-')));
      expect(error.message, isNot(contains('Bearer')));
      expect(error.message, isNot(contains('Authorization')));
      expect(error.message, isNot(contains(_bodyMarker)));
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_echoKey'),
        reason: '鉴权失败同样不能把回显 body 带进异常',
      );
      expect(server.streamAttempts, 1);
    });
  });

  group('② AsrService.probe：healthDetail 不含 Key，仍给出可执行原因', () {
    test('stream 模式 WS 503 + 回显 Authorization：只给 HTTP 503 与批量建议', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.maxStreamSessions = 0;
      server.wsRejectStatus = 503;
      server.wsRejectBodyBuilder = _echoBody;

      final h = await _ServiceHarness.boot(
        server: server,
        key: _echoKey,
        streamProbe: probeAsrWebSocket,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      final availability = await h.service.probe();

      expect(availability.available, isFalse);
      expect(h.service.health.value, AsrServiceHealth.failed);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('WebSocket 握手失败'));
      expect(detail, contains('HTTP 503'));
      expect(detail, contains('改用批量模式'), reason: '失败原因必须给出下一步动作');
      expect(detail, isNot(contains('sk-')));
      expect(detail, isNot(contains('Bearer')));
      expect(detail, isNot(contains('Authorization')));
      expect(detail, isNot(contains(_bodyMarker)));
      expect(detail, isNot(contains('upstream refused')));
      expect(
        h.logs.every((line) => !line.contains(_echoKey)),
        isTrue,
        reason: 'probe 路径的日志同样不得含 Key：${h.logs}',
      );
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_echoKey'),
      );
      expect(server.streamAttempts, 1);
      expect(server.streams, isEmpty);
      expect(server.transcriptionRequests, 0, reason: 'stream 模式失败不得偷偷改走批量');
    });

    test('auto 模式 WS 503 + 回显 Authorization：降级说明同样不含 Key', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.maxStreamSessions = 0;
      server.wsRejectStatus = 503;
      server.wsRejectBodyBuilder = _echoBody;

      final h = await _ServiceHarness.boot(
        server: server,
        key: _echoKey,
        mode: AsrMode.auto,
        streamProbe: probeAsrWebSocket,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      final availability = await h.service.probe();

      expect(availability.available, isTrue);
      expect(h.service.health.value, AsrServiceHealth.stopped);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('ASR 服务可用（批量）'));
      expect(detail, contains('已降级为批量'));
      expect(detail, contains('HTTP 503'));
      expect(detail, isNot(contains('ASR 服务可用（流式）')));
      expect(detail, isNot(contains('sk-')));
      expect(detail, isNot(contains('Bearer')));
      expect(detail, isNot(contains('Authorization')));
      expect(detail, isNot(contains(_bodyMarker)));
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_echoKey'),
      );
      expect(server.transcriptionRequests, 0);
    });
  });

  group('③ take / 重连日志：不含 Key，保留状态码', () {
    test('take 初次握手 503：重连日志干净，3 次重试后 session_lost', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final h = await _ServiceHarness.boot(server: server, key: _takeKey);
      addTearDown(h.dispose);
      expect(h.service.health.value, AsrServiceHealth.ready);

      server.maxStreamSessions = 0;
      server.wsRejectStatus = 503;
      server.wsRejectBodyBuilder = _echoBody;

      final errorEvent = h.service.events
          .firstWhere((event) => event.isError)
          .timeout(const Duration(seconds: 10));
      h.service.startTake(701, fileId: 9);

      final error = await errorEvent;
      expect(error.code, 'session_lost');
      expect(error.takeToken, 701);
      expect(h.service.health.value, AsrServiceHealth.failed);
      await waitUntil(
        () => h.logs.any((line) => line.contains('HTTP 503')),
        reason: '重连日志必须记录可诊断的状态码',
      );

      final reconnectLogs = h.logs
          .where((line) => line.contains('连接中断'))
          .toList(growable: false);
      expect(reconnectLogs, isNotEmpty);
      for (final line in h.logs) {
        expect(line, isNot(contains('sk-')));
        expect(line, isNot(contains('Bearer')));
        expect(line, isNot(contains('Authorization')));
        expect(line, isNot(contains(_bodyMarker)));
        expect(line, isNot(contains('upstream refused')));
      }
      expect(
        reconnectLogs.every(
          (line) => line.contains('ASR WebSocket 握手返回 HTTP 503'),
        ),
        isTrue,
        reason: '每条重连日志都必须带状态码：$reconnectLogs',
      );
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_takeKey'),
        reason: '服务端回显了 Key，日志仍必须是干净的',
      );
      expect(server.streamAttempts, 4, reason: '初次握手 + 3 次重连；503 非鉴权，允许重试');
    });

    test('已建流掉线后重连 503：重连日志只含状态码', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final h = await _ServiceHarness.boot(server: server, key: _takeKey);
      addTearDown(h.dispose);

      h.service.startTake(702, fileId: 10);
      await waitUntil(() => server.streams.isNotEmpty, reason: '首个 WS 会话');
      final session = server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));

      // 之后的所有握手都 503 + 回显 Authorization。
      server.maxStreamSessions = server.streams.length;
      server.wsRejectStatus = 503;
      server.wsRejectBodyBuilder = _echoBody;

      await session.close(); // 服务端正常关闭 → 客户端重连同一 take

      await waitUntil(
        () =>
            h.logs.any((line) => line.contains('ASR WebSocket 握手返回 HTTP 503')),
        timeout: const Duration(seconds: 5),
        reason: '重连握手失败必须进入日志',
      );
      for (final line in h.logs) {
        expect(line, isNot(contains('sk-')));
        expect(line, isNot(contains('Bearer')));
        expect(line, isNot(contains('Authorization')));
        expect(line, isNot(contains(_bodyMarker)));
        expect(line, isNot(contains('upstream refused')));
      }
      expect(
        server.lastWsRejectBody,
        contains('Authorization: Bearer $_takeKey'),
      );
      expect(
        h.service.health.value,
        isNot(AsrServiceHealth.failed),
        reason: '一次失败重连仍是 recovering（starting），不是 session_lost',
      );

      // 取消后续重连 timer，避免测试结束时还有挂起的网络活动。
      await h.service.stop();
    });
  });

  group('④ 正常 101 握手不受脱敏改动影响', () {
    test('AsrWebSocketConnection.connect：101 成功并携带 Bearer', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);

      final connection = await AsrWebSocketConnection.connect(
        Uri.parse('${server.wsBaseUrl}/v1/stream?sample_rate=48000'),
        bearer: _echoKey,
        timeout: const Duration(seconds: 3),
      );
      expect(connection.isOpen, isTrue);

      await waitUntil(() => server.streams.isNotEmpty, reason: '服务端 101 会话');
      final session = server.streams.single;
      expect(session.authorization, 'Bearer $_echoKey');
      expect(session.uri.path, '/v1/stream');
      expect(session.uri.queryParameters['sample_rate'], '48000');
      expect(session.startToken, isNull, reason: '纯握手不得发送 start');

      await connection.close();
      await waitUntil(() => session.closed, reason: '客户端关闭连接');
      expect(server.streamAttempts, 1);
    });

    test('probeAsrWebSocket：101 即成功、立即关闭、不发 start/音频', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);

      await probeAsrWebSocket(
        Uri.parse('${server.wsBaseUrl}/v1/stream?sample_rate=48000'),
        bearer: _echoKey,
        timeout: const Duration(seconds: 3),
      );

      expect(server.streamAttempts, 1);
      await waitUntil(() => server.streams.isNotEmpty, reason: '探测会话');
      final session = server.streams.single;
      expect(session.authorization, 'Bearer $_echoKey');
      expect(session.startToken, isNull);
      expect(session.receivedBytes, 0);
      await waitUntil(() => session.closed, reason: '探测后立即关闭');
    });
  });

  group('⑤ 回显 body 不进入 stderr / 生产日志文件', () {
    late AppTestRoot root;
    late File logFile;

    setUpAll(() async {
      root = await installAppTestRoot('anker_asr_redaction_');
      logFile = File(AppPaths.logsPath('soundcore-asr.log'));
      // Keep the singleton on the 0600-file backend; a missing plugin channel
      // would also work but can cost the 3 s probe timeout.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_keychainChannel, (call) async {
            if (call.method == 'probe') {
              return <String, Object?>{
                'available': false,
                'message': 'test: no keychain',
              };
            }
            return null;
          });
    });

    tearDownAll(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_keychainChannel, null);
      AsrSettingsStore.debugFileOverride = null;
      await AsrSettingsStore.debugDrainPendingWrites();
      await removeAppTestRoot(root);
    });

    test(
      '生产 AsrService.instance：take 重连 503 的 body/Key 不落 debugPrint/日志',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);

        // Capture what production _log() would emit via debugPrint.
        final printed = <String>[];
        final originalDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) printed.add(message);
        };
        addTearDown(() => debugPrint = originalDebugPrint);

        // AsrService.instance keeps logSink == null, so _log() really writes
        // AppPaths.logsPath('soundcore-asr.log'); forTesting would reroute it.
        final service = AsrService.instance;
        addTearDown(service.stop);

        final applied = await service.applySettings(
          AsrSettings(
            enabled: true,
            baseUrl: server.baseUrl,
            mode: AsrMode.stream,
            timeoutMs: 3000,
          ),
          apiKey: _takeKey,
        );
        expect(applied.ok, isTrue, reason: applied.message);
        expect(applied.settings.apiKeyRef, AsrSettings.apiKeyRefFile);
        expect(applied.message, isNot(contains(_takeKey)));

        service.start();
        await waitUntil(
          () => service.health.value == AsrServiceHealth.ready,
          reason: '生产单例就绪（HTTP + WS 101 probe）',
        );
        // The preparation WS probe is a real 101 session; wait for it to close
        // before switching the server to reject mode.
        await waitUntil(() => server.streams.isNotEmpty, reason: '探测 WS 会话');
        final probeSession = server.streams.last;
        await waitUntil(() => probeSession.closed, reason: '探测 WS 已关闭');

        server.maxStreamSessions = server.streams.length;
        server.wsRejectStatus = 503;
        server.wsRejectBodyBuilder = _echoBody;

        service.startTake(703, fileId: 11);
        await waitUntil(
          () =>
              logFile.existsSync() &&
              logFile.readAsStringSync().contains(
                'ASR WebSocket 握手返回 HTTP 503',
              ),
          timeout: const Duration(seconds: 10),
          reason: 'take 重连日志落盘（Release 下 debugPrint 是空操作）',
        );
        await service.stop();

        expect(
          server.lastWsRejectBody,
          contains('Authorization: Bearer $_takeKey'),
          reason: '服务端确实回显了这次请求的 Key',
        );

        final logText = logFile.readAsStringSync();
        expect(logText, contains('连接中断'));
        expect(logText, contains('HTTP 503'));
        for (final text in <String>[logText, printed.join('\n')]) {
          expect(text, isNot(contains(_takeKey)));
          expect(text, isNot(contains('sk-')));
          expect(text, isNot(contains('Bearer')));
          expect(text, isNot(contains('Authorization')));
          expect(text, isNot(contains(_bodyMarker)));
          expect(text, isNot(contains('upstream refused')));
        }
        expect(
          printed.any((line) => line.contains('HTTP 503')),
          isTrue,
          reason: 'debugPrint 仍应保留可诊断的状态码',
        );
      },
    );
  });
}

/// Runs a connect expected to fail with [AsrTransportException], and returns
/// it without ever reading the reject body in the test itself.
Future<AsrTransportException> _connectFailure(
  FakeAsrServer server, {
  required String bearer,
}) async {
  Object? failure;
  try {
    final connection = await AsrWebSocketConnection.connect(
      Uri.parse('${server.wsBaseUrl}/v1/stream?sample_rate=48000'),
      bearer: bearer,
      timeout: const Duration(seconds: 3),
    );
    await connection.close();
  } catch (error) {
    failure = error;
  }
  expect(
    failure,
    isA<AsrTransportException>(),
    reason: '非 101 必须映射为 AsrTransportException，实际：$failure',
  );
  return failure as AsrTransportException;
}

/// Minimal service + fake server + fake PcmTap for the probe/take cases.
class _ServiceHarness {
  _ServiceHarness._(this.service, this.server, this.tap, this.logs);

  static Future<_ServiceHarness> boot({
    required FakeAsrServer server,
    required String? key,
    AsrMode mode = AsrMode.stream,
    AsrStreamProbe? streamProbe,
    Duration finalTimeout = const Duration(seconds: 2),
    bool probe = true,
    bool start = true,
  }) async {
    final tap = await FakePcmTap.start();
    final logs = <String>[];
    final settings = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: key == null ? null : AsrSettings.apiKeyRefMemory,
      mode: mode,
      timeoutMs: 3000,
    );
    final service = AsrService.forTesting(
      settingsLoader: () async => settings,
      settingsSaver: (_) async {},
      secretStore: key == null ? null : MemoryAsrSecretStore(initial: key),
      pcmPort: tap.port,
      tailDrain: Duration.zero,
      finalTimeout: finalTimeout,
      connectTimeout: const Duration(seconds: 3),
      streamProbe: streamProbe,
      wsProbeTimeout: const Duration(seconds: 3),
      logSink: logs.add,
    );
    final harness = _ServiceHarness._(service, server, tap, logs);
    if (probe) {
      final availability = await service.probe();
      if (start && availability.available) {
        service.start();
        await waitUntil(
          () => service.health.value == AsrServiceHealth.ready,
          reason: 'ASR 服务就绪',
        );
      }
    }
    return harness;
  }

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final List<String> logs;

  Future<void> dispose() async {
    await service.dispose();
    await tap.close();
  }
}
