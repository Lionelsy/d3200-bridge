// Hardening coverage for AsrService lifecycle, protocol anomalies and take
// bookkeeping. Every endpoint is a real loopback socket (port 0) or an
// injected client double; no test assumes timing beyond condition waits.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';
import '../support/timer_probe.dart';

/// Loopback traffic must not be routed through a locally configured HTTP
/// proxy; the real socket is the code under test.
class _LoopbackDirectHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (Uri uri) => 'DIRECT';
    return client;
  }
}

AsrSettings _streamSettings(String baseUrl) => AsrSettings(
  enabled: true,
  baseUrl: baseUrl,
  mode: AsrMode.stream,
  chunkSeconds: 60,
  timeoutMs: 3000,
);

AsrSettings _batchSettings(String baseUrl) => AsrSettings(
  enabled: true,
  baseUrl: baseUrl,
  mode: AsrMode.batch,
  chunkSeconds: 60,
  timeoutMs: 3000,
);

class _Live {
  _Live(this.service, this.server, this.tap, this.events, this.logs);

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final List<AsrEvent> events;
  final List<String> logs;
  late final StreamSubscription<AsrEvent> sub;

  Future<void> close() async {
    await sub.cancel();
    await service.dispose();
    await server.close();
    await tap.close();
  }
}

Future<_Live> _startLive({
  required FakeAsrServer server,
  required FakePcmTap tap,
  required AsrSettings settings,
  Duration tailDrain = Duration.zero,
  Duration finalTimeout = const Duration(seconds: 5),
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
  AsrHttpClient? httpClient,
  AsrSecretStore? secretStore,
  bool start = true,
}) async {
  final events = <AsrEvent>[];
  final logs = <String>[];
  final service = AsrService.forTesting(
    settingsLoader: () async => settings,
    secretStore: secretStore,
    httpClient: httpClient,
    pcmPort: tap.port,
    tailDrain: tailDrain,
    finalTimeout: finalTimeout,
    retryPolicy: retryPolicy,
    logSink: logs.add,
  );
  final live = _Live(service, server, tap, events, logs);
  live.sub = service.events.listen(events.add);
  await service.loadSettings();
  if (start) {
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ASR service ready',
    );
  }
  return live;
}

/// Minimal raw WebSocket server: answers /health and /v1/models, upgrades
/// /v1/stream and lets a test push arbitrary frames.
class _RawStreamServer {
  HttpServer? _server;
  final List<WebSocket> _sockets = <WebSocket>[];
  final List<String> received = <String>[];
  void Function(WebSocket ws, String text)? onText;

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle);
  }

  String get baseUrl => 'http://127.0.0.1:${_server!.port}';

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.uri.path == '/v1/stream' &&
          WebSocketTransformer.isUpgradeRequest(request)) {
        final ws = await WebSocketTransformer.upgrade(request);
        _sockets.add(ws);
        ws.listen(
          (data) {
            if (data is String) {
              received.add(data);
              onText?.call(ws, data);
            }
          },
          onError: (_) {},
          onDone: () {
            _sockets.remove(ws);
          },
          cancelOnError: false,
        );
        return;
      }
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      request.response.persistentConnection = false;
      request.response.write(
        request.uri.path == '/v1/models'
            ? jsonEncode(<String, Object?>{
                'object': 'list',
                'data': <Object>[],
              })
            : jsonEncode(<String, Object?>{'status': 'ok'}),
      );
      await request.response.close();
    } catch (_) {
      // The client may have closed during shutdown.
    }
  }

  Future<void> close() async {
    for (final ws in _sockets.toList(growable: false)) {
      try {
        await ws.close();
      } catch (_) {}
    }
    _sockets.clear();
    await _server?.close(force: true);
  }
}

class _ThrowingReadSecretStore implements AsrSecretStore {
  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;

  @override
  Future<AsrSecretProbe> probe() async =>
      const AsrSecretProbe.available();

  @override
  Future<String?> read() async => throw StateError('secret read exploded');

  @override
  Future<bool> write(String secret) async => false;

  @override
  Future<void> delete() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _LoopbackDirectHttpOverrides();

  test('stop during tailDrain cancels the take with no late callbacks', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final settings = _batchSettings(server.baseUrl);
    final probe = TimerProbe();
    final events = <AsrEvent>[];
    final logs = <String>[];
    late AsrService service;
    late StreamSubscription<AsrEvent> sub;

    addTearDown(() async {
      probe.cancelAll();
      await sub.cancel();
      await service.dispose();
      await server.close();
      await tap.close();
    });

    await probe.run(() async {
      service = AsrService.forTesting(
        settingsLoader: () async => settings,
        pcmPort: tap.port,
        tailDrain: const Duration(milliseconds: 45),
        logSink: logs.add,
      );
      sub = service.events.listen(events.add);
      await service.loadSettings();
      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.ready,
        reason: 'batch service ready',
      );
      service.startTake(7);
      await tap.waitForClients(1, timeout: const Duration(seconds: 3));
      await waitUntil(
        () => probe.activeTimers.isNotEmpty,
        reason: 'batch chunk timer active',
      );

      service.stopTake(7);
      await service.stop();
      expect(service.health.value, AsrServiceHealth.stopped);
      expect(service.healthDetail.value, '在线转写已停止');

      // The drain delay is not cancelled by abort(); wait for its bounded
      // window to expire and exercise the late-aborted branch.
      await waitUntil(
        () => !probe.hasActiveTimers,
        timeout: const Duration(seconds: 3),
        reason: 'tailDrain timer expired',
      );
      // The drain continuation runs after its timer fires; drain the event
      // queue deterministically instead of sleeping.
      await pumpEventQueue();
      expect(events.where((e) => e.takeToken == 7), isEmpty);
      expect(events.where((e) => e.takeToken == 7 && e.isFinal), isEmpty);
      expect(service.health.value, AsrServiceHealth.stopped);
    });
  });

  test(
    'stream stop with server close and no final emits the last partial at once',
    () async {
      final server = await FakeAsrServer.start();
      final tap = await FakePcmTap.start();
      server.sendFinalOnStop = false;
      final settings = _streamSettings(server.baseUrl);
      final live = await _startLive(
        server: server,
        tap: tap,
        settings: settings,
        // An hour-long final timeout proves the fallback does not wait for it:
        // closing the socket settles the stop immediately.
        finalTimeout: const Duration(hours: 1),
      );
      addTearDown(live.close);

      live.service.startTake(8);
      await waitUntil(
        () => server.streams.length == 1,
        reason: 'stream session opened',
      );
      final session = server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 2));
      session.sendPartial('草稿');
      await waitUntil(
        () => live.events.any((e) => e.isPartial && e.text == '草稿'),
        reason: 'partial delivered',
      );

      live.service.stopTake(8);
      await session.stopped.future.timeout(const Duration(seconds: 2));
      // Close the socket without a final frame while the stop is pending.
      await session.close();

      await waitUntil(
        () => live.events.any((e) => e.isFinal && e.takeToken == 8),
        reason: 'local fallback final',
      );
      final finals = live.events.where((e) => e.isFinal).toList();
      expect(finals, hasLength(1));
      expect(finals.single.text, '草稿');
      expect(live.events.where((e) => e.isError), isEmpty);
      await pumpEventQueue();
      expect(live.events.where((e) => e.isFinal), hasLength(1));
    },
  );

  test('protocol anomalies are ignored with markers while valid frames parse', () async {
    final raw = _RawStreamServer();
    await raw.start();
    final tap = await FakePcmTap.start();
    addTearDown(() async {
      await raw.close();
      await tap.close();
    });

    raw.onText = (ws, text) {
      Map<String, dynamic>? decoded;
      try {
        final value = jsonDecode(text);
        if (value is Map<String, dynamic>) decoded = value;
      } catch (_) {}
      if (decoded?['type'] != 'start' || decoded?['token'] != 11) return;
      ws.add(Uint8List.fromList(<int>[0, 1, 2, 3]));
      ws.add('{not json');
      ws.add(jsonEncode(<String, Object?>{
        'type': 'mystery',
        'token': 11,
      }));
      ws.add(jsonEncode(<String, Object?>{
        'type': 'partial',
        'token': 999,
        'text': '错误 token',
      }));
      ws.add(jsonEncode(<String, Object?>{
        'type': 'partial',
        'token': 11,
        'text': '有效片段',
      }));
    };

    final events = <AsrEvent>[];
    final logs = <String>[];
    final service = AsrService.forTesting(
      settingsLoader: () async => _streamSettings(raw.baseUrl),
      pcmPort: tap.port,
      logSink: logs.add,
    );
    final sub = service.events.listen(events.add);
    addTearDown(() async {
      await sub.cancel();
      await service.dispose();
    });

    await service.loadSettings();
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'raw stream service ready',
    );
    service.startTake(11);
    await waitUntil(
      () => events.any((e) => e.isPartial && e.text == '有效片段'),
      reason: 'valid partial after anomalies',
    );

    expect(events.where((e) => e.isPartial).map((e) => e.text), <String>[
      '有效片段',
    ]);
    expect(logs, contains('[ASR] 忽略非文本帧'));
    expect(logs, contains('[ASR] 忽略无法解析的服务端消息'));
    expect(logs, contains('[ASR] 忽略 token 不匹配的消息'));
    expect(logs, contains('[ASR] 忽略未知消息类型 mystery'));
    await service.stop();
  });

  test('early final is kept as prefix and published once after stop', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final live = await _startLive(
      server: server,
      tap: tap,
      settings: _streamSettings(server.baseUrl),
    );
    addTearDown(live.close);

    live.service.startTake(12);
    await waitUntil(() => server.streams.length == 1, reason: 'stream opened');
    final session = server.streams.single;
    await session.started.future.timeout(const Duration(seconds: 2));

    session.sendFinal('早到文本');
    await waitUntil(
      () => live.logs.any((line) => line.contains('收到提前 final，作为重连前缀保留')),
      reason: 'early final marker logged',
    );
    // Let every pending microtask and event callback run before asserting no
    // final was published for the early server final.
    await pumpEventQueue();
    expect(live.events.where((e) => e.isFinal), isEmpty);

    live.service.stopTake(12);
    await waitUntil(
      () => live.events.any((e) => e.isFinal && e.takeToken == 12),
      reason: 'final after early prefix',
    );
    final finals = live.events.where((e) => e.isFinal).toList();
    expect(finals, hasLength(1));
    expect(finals.single.text, '早到文本收到 0 字节');
    await waitUntil(() => session.closed, reason: 'session closed after stop');
    await pumpEventQueue();
    expect(live.events.where((e) => e.isFinal), hasLength(1));
  });

  for (final code in <String>['auth_failed', 'unauthorized', 'forbidden']) {
    test('server error $code fails auth without a final', () async {
      final server = await FakeAsrServer.start();
      final tap = await FakePcmTap.start();
      final live = await _startLive(
        server: server,
        tap: tap,
        settings: _streamSettings(server.baseUrl),
      );
      addTearDown(live.close);

      live.service.startTake(20);
      await waitUntil(
        () => server.streams.length == 1,
        reason: 'stream opened',
      );
      final session = server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 2));

      session.sendError(code);
      await waitUntil(
        () =>
            live.events.any((e) => e.isError && e.code == 'auth_failed') &&
            live.service.health.value == AsrServiceHealth.failed,
        reason: 'auth failure surfaced',
      );
      await waitUntil(
        () => session.closed,
        reason: 'session socket closed',
      );
      await pumpEventQueue();

      expect(live.events.where((e) => e.isFinal), isEmpty);
      expect(live.events.where((e) => e.isError), hasLength(1));
      expect(live.events.single.code, 'auth_failed');
      expect(live.service.healthDetail.value, 'ASR 鉴权失败（$code）');
    });
  }

  test('non-auth server error emits its code and the session keeps going', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final live = await _startLive(
      server: server,
      tap: tap,
      settings: _streamSettings(server.baseUrl),
    );
    addTearDown(live.close);

    live.service.startTake(21);
    await waitUntil(() => server.streams.length == 1, reason: 'stream opened');
    final session = server.streams.single;
    await session.started.future.timeout(const Duration(seconds: 2));

    session.sendError('rate_limited');
    await waitUntil(
      () => live.events.any((e) => e.isError && e.code == 'rate_limited'),
      reason: 'non-auth error event',
    );
    expect(live.service.health.value, AsrServiceHealth.ready);
    expect(live.service.healthDetail.value, contains('ASR 服务已就绪'));

    session.sendPartial('继续');
    await waitUntil(
      () => live.events.any((e) => e.isPartial && e.text == '继续'),
      reason: 'partial after non-auth error',
    );
    live.service.stopTake(21);
    await waitUntil(
      () => live.events.any((e) => e.isFinal && e.takeToken == 21),
      reason: 'final after non-auth error',
    );
    expect(live.events.where((e) => e.code == 'auth_failed'), isEmpty);
  });

  test('probe contains a secret-store read failure as unavailable', () async {
    final events = <AsrEvent>[];
    final logs = <String>[];
    final client = RecordingHttpClient();
    final store = _ThrowingReadSecretStore();
    final service = AsrService.forTesting(
      settingsLoader: () async => const AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:9',
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        mode: AsrMode.stream,
        timeoutMs: 3000,
      ),
      secretStore: store,
      httpClient: client,
      logSink: logs.add,
    );
    final sub = service.events.listen(events.add);
    addTearDown(() async {
      await sub.cancel();
      await service.dispose();
    });

    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, contains('ASR 服务检查失败'));
    expect(availability.reason, contains('secret read exploded'));
    expect(service.health.value, AsrServiceHealth.failed);
    expect(service.healthDetail.value, availability.reason);
    expect(client.gets, isEmpty);
    await waitUntil(
      () => events.any(
        (e) => e.isError && e.code == 'probe_failed' && e.takeToken == 0,
      ),
      reason: 'probe_failed service error delivered',
    );
    expect(
      events.where(
        (e) => e.isError && e.code == 'probe_failed' && e.takeToken == 0,
      ),
      hasLength(1),
    );
    expect(logs.any((line) => line.contains('probe failed')), isTrue);
  });

  test('start contains a secret-store read failure as failed without throwing', () async {
    final events = <AsrEvent>[];
    final logs = <String>[];
    final client = RecordingHttpClient();
    final store = _ThrowingReadSecretStore();
    final service = AsrService.forTesting(
      settingsLoader: () async => const AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:9',
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        mode: AsrMode.stream,
        timeoutMs: 3000,
      ),
      secretStore: store,
      httpClient: client,
      logSink: logs.add,
    );
    final sub = service.events.listen(events.add);
    addTearDown(() async {
      await sub.cancel();
      await service.dispose();
    });

    await service.loadSettings();
    service.start();
    await waitUntil(
      () =>
          service.health.value == AsrServiceHealth.failed &&
          events.any((e) => e.isError && e.code == 'start_failed'),
      reason: 'start outer catch',
    );
    expect(service.healthDetail.value, contains('ASR 服务连接失败'));
    expect(service.healthDetail.value, contains('secret read exploded'));
    expect(client.gets, isEmpty);
    expect(
      events.where((e) => e.isError && e.code == 'start_failed'),
      hasLength(1),
    );
    expect(logs.any((line) => line.contains('start failed')), isTrue);
  });

  test('applySettings to a new URL aborts the old session and restarts on the new one', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(() async {
      await oldServer.close();
      await newServer.close();
      await tap.close();
    });

    final settingsA = _streamSettings(oldServer.baseUrl);
    final events = <AsrEvent>[];
    final logs = <String>[];
    final healthValues = <AsrServiceHealth>[];
    final service = AsrService.forTesting(
      settingsLoader: () async => settingsA,
      pcmPort: tap.port,
      logSink: logs.add,
    );
    final sub = service.events.listen(events.add);
    void onHealth() => healthValues.add(service.health.value);
    service.health.addListener(onHealth);
    addTearDown(() async {
      service.health.removeListener(onHealth);
      await sub.cancel();
      await service.dispose();
    });

    await service.loadSettings();
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ready on old server',
    );
    service.startTake(31);
    await waitUntil(
      () => oldServer.streams.length == 1,
      reason: 'old stream session',
    );
    final oldSession = oldServer.streams.single;
    await oldSession.started.future.timeout(const Duration(seconds: 2));
    final startingCountBefore = healthValues
        .where((h) => h == AsrServiceHealth.starting)
        .length;

    final settingsB = _streamSettings(newServer.baseUrl);
    final result = await service.applySettings(settingsB);
    expect(result.ok, isTrue);
    expect(result.settings.baseUrl, settingsB.baseUrl);

    await waitUntil(
      () =>
          healthValues.where((h) => h == AsrServiceHealth.starting).length >
              startingCountBefore &&
          service.health.value == AsrServiceHealth.ready,
      reason: 'restart starting then ready',
    );
    await waitUntil(
      () => oldSession.closed,
      timeout: const Duration(seconds: 2),
      reason: 'old session closed by restart',
    );
    await pumpEventQueue();
    expect(events.where((e) => e.takeToken == 31), isEmpty);
    expect(service.healthDetail.value, contains('ASR 服务已就绪（流式）'));

    service.startTake(32);
    await waitUntil(
      () => newServer.streams.length == 1,
      reason: 'new stream session',
    );
    final newSession = newServer.streams.single;
    await newSession.started.future.timeout(const Duration(seconds: 2));
    expect(newSession.startToken, 32);
    expect(oldServer.streams, hasLength(1));

    service.stopTake(32);
    await waitUntil(
      () => events.any((e) => e.isFinal && e.takeToken == 32),
      reason: 'final from new server',
    );
    expect(events.where((e) => e.takeToken == 31 && e.isFinal), isEmpty);
  });

  test('pending and live take binding updates fileId and stopTake drops pending takes', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(() async {
      await server.close();
      await tap.close();
    });

    final settings = _streamSettings(server.baseUrl);
    final events = <AsrEvent>[];
    final logs = <String>[];
    final gate = Completer<void>();
    var getCount = 0;
    final client = RecordingHttpClient(
      onGet: (uri, bearer) async {
        getCount++;
        if (getCount == 1) await gate.future;
        if (uri.path == '/health') {
          return AsrHttpResult(
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"status":"ok"}')),
          );
        }
        return AsrHttpResult(
          statusCode: 200,
          body: Uint8List.fromList(utf8.encode('{"object":"list","data":[]}')),
        );
      },
    );
    final service = AsrService.forTesting(
      settingsLoader: () async => settings,
      httpClient: client,
      pcmPort: tap.port,
      logSink: logs.add,
    );
    final sub = service.events.listen(events.add);
    addTearDown(() async {
      await sub.cancel();
      await service.dispose();
    });

    await service.loadSettings();
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.starting,
      reason: 'starting while probe gate is closed',
    );

    // Queue two takes while starting; bind one, drop the other.
    service.startTake(50);
    service.startTake(51);
    service.bindFile(50, 9001);
    service.stopTake(51);

    gate.complete();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ready after gate opened',
    );
    await waitUntil(
      () => server.streams.length == 1,
      reason: 'only queued take 50 opened',
    );
    final session = server.streams.single;
    await session.started.future.timeout(const Duration(seconds: 2));
    expect(session.startToken, 50);
    expect(session.startFileId, 9001);
    expect(
      server.streams.where((s) => s.startToken == 51),
      isEmpty,
      reason: 'stopped pending take never starts',
    );

    // Repeating startTake for a live session only updates its fileId.
    service.startTake(50, fileId: 9003);
    expect(server.streams, hasLength(1));
    expect(tap.clientCount, 1);
    session.sendPartial('带文件号的片段');
    await waitUntil(
      () => events.any((e) => e.isPartial && e.text == '带文件号的片段'),
      reason: 'partial carries updated fileId',
    );
    expect(
      events
          .where((e) => e.isPartial && e.text == '带文件号的片段')
          .single
          .fileId,
      9003,
    );
    expect(server.streams.length, 1, reason: 'no second session was opened');
  });

  test('batch retries immediately on Retry-After zero without base backoff', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(() async {
      await server.close();
      await tap.close();
    });
    server.transcriptionStatusFor = (upload) => upload.index == 0 ? 429 : 200;
    server.transcriptionRetryAfter = '0';
    server.transcriptionText = (upload) => '第二次成功';

    final settings = _batchSettings(server.baseUrl);
    final live = await _startLive(
      server: server,
      tap: tap,
      settings: settings,
      retryPolicy: const AsrRetryPolicy(
        baseDelay: Duration(minutes: 5),
        maxDelay: Duration(minutes: 5),
      ),
    );
    addTearDown(live.close);

    live.service.startTake(41);
    await tap.waitForClients(1, timeout: const Duration(seconds: 3));
    await tap.write(pcm16(20));
    await tap.drainAndWaitForReconnect();

    live.service.stopTake(41);
    // A five-minute base backoff would blow the condition-wait deadline;
    // Retry-After: 0 completes the retry immediately instead.
    await waitUntil(
      () => live.events.any((e) => e.isFinal && e.takeToken == 41),
      reason: 'final after zero-delay retry',
    );

    expect(server.batches, hasLength(2));
    expect(
      live.events.any(
        (e) => e.isPartial && e.takeToken == 41 && e.text == '第二次成功',
      ),
      isTrue,
    );
    expect(
      live.events.where((e) => e.isFinal && e.takeToken == 41).single.text,
      '第二次成功',
    );
    expect(live.events.where((e) => e.isError), isEmpty);
    expect(
      live.logs.any(
        (line) => line.contains('第 2 次尝试') && line.contains('等待 0ms'),
      ),
      isTrue,
    );
  });

  test('batch fails fast when Retry-After exceeds maxRetryAfter', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(() async {
      await server.close();
      await tap.close();
    });
    server.transcriptionStatus = 429;
    server.transcriptionRetryAfter = '11';

    final settings = _batchSettings(server.baseUrl);
    final live = await _startLive(
      server: server,
      tap: tap,
      settings: settings,
      retryPolicy: const AsrRetryPolicy(
        baseDelay: Duration(seconds: 30),
        maxDelay: Duration(seconds: 30),
      ),
    );
    addTearDown(live.close);

    live.service.startTake(42);
    await tap.waitForClients(1, timeout: const Duration(seconds: 3));
    await tap.write(pcm16(20));
    await tap.drainAndWaitForReconnect();

    live.service.stopTake(42);
    // Retry-After 11 exceeds maxRetryAfter (default 10 s): a scheduled retry
    // would wait at least 11 s and blow the condition-wait deadline.
    await waitUntil(
      () => live.events.any(
        (e) => e.isError && e.takeToken == 42 && e.code == 'batch_failed',
      ),
      reason: 'batch_failed without waiting 11s',
    );

    expect(server.batches, hasLength(1));
    expect(
      live.logs.any((line) => line.contains('第 2 次尝试')),
      isFalse,
      reason: 'Retry-After above maxRetryAfter fails before scheduling a retry',
    );
    // Once the stopped session emits its final no further upload can be
    // scheduled; the final is a deterministic barrier for the negative check.
    await waitUntil(
      () => live.events.any((e) => e.isFinal && e.takeToken == 42),
      reason: 'session closed after fail-fast batch error',
    );
    await pumpEventQueue();
    expect(server.batches, hasLength(1));
  });
}
