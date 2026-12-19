// Service-level retry and finalization guards for the batch path:
//   * transient connection reset retries only the failed chunk;
//   * 401 is never retried;
//   * finalization aborts the in-flight abort token and late completions
//     neither emit partials/errors nor mutate health;
//   * AsrLocalClient.upload forwards the abort token.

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

class _GatedUpload {
  _GatedUpload({required this.abort});

  final AsrRequestAbort? abort;
  final Completer<String> gate = Completer<String>();

  bool get isAborted => abort?.isAborted ?? false;
}

class _GatedUploadClient extends AsrHttpClient {
  final List<_GatedUpload> uploads = <_GatedUpload>[];

  @override
  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    return AsrHttpResult(
      statusCode: 200,
      body: Uint8List.fromList(utf8.encode('{"status":"ok"}')),
    );
  }

  @override
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    final upload = _GatedUpload(abort: abort);
    uploads.add(upload);
    return upload.gate.future;
  }

  void release(_GatedUpload upload, String text) {
    if (!upload.gate.isCompleted) upload.gate.complete(text);
  }

  void releaseError(_GatedUpload upload, Object error) {
    if (!upload.gate.isCompleted) upload.gate.completeError(error);
  }

  void releaseAll() {
    for (final upload in uploads) {
      if (!upload.gate.isCompleted) upload.gate.complete('收尾');
    }
  }
}

class _Harness {
  _Harness(this.service, this.server, this.tap, this.logs) {
    _eventsSub = service.events.listen(events.add);
  }

  static Future<_Harness> boot({
    AsrMode mode = AsrMode.batch,
    int chunkSeconds = 1,
    Duration finalTimeout = const Duration(seconds: 3),
    AsrHttpClient? httpClient,
    AsrRetryPolicy? retryPolicy,
  }) async {
    final fakeServer = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final logs = <String>[];
    final service = AsrService.forTesting(
      settingsLoader: () async => AsrSettings(
        enabled: true,
        baseUrl: fakeServer.baseUrl,
        mode: mode,
        chunkSeconds: chunkSeconds,
        timeoutMs: 3000,
      ),
      settingsSaver: (_) async {},
      secretStore: MemoryAsrSecretStore(),
      httpClient: httpClient,
      pcmPort: tap.port,
      tailDrain: Duration.zero,
      finalTimeout: finalTimeout,
      retryPolicy:
          retryPolicy ??
          const AsrRetryPolicy(
            maxAttempts: 3,
            baseDelay: Duration(milliseconds: 10),
            maxDelay: Duration(milliseconds: 50),
          ),
      logSink: logs.add,
    );
    final harness = _Harness(service, fakeServer, tap, logs);
    final availability = await service.probe();
    if (!availability.available) {
      fail('probe failed: ${availability.reason}');
    }
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ASR 批量会话就绪',
    );
    return harness;
  }

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final List<String> logs;
  final List<AsrEvent> events = <AsrEvent>[];
  late final StreamSubscription<AsrEvent> _eventsSub;

  List<AsrEvent> get partials =>
      events.where((event) => event.isPartial).toList(growable: false);
  List<AsrEvent> get finals =>
      events.where((event) => event.isFinal).toList(growable: false);
  List<AsrEvent> get errors =>
      events.where((event) => event.isError).toList(growable: false);

  Future<AsrEvent> nextFinal({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isFinal).timeout(timeout);

  Future<AsrEvent> nextError({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isError).timeout(timeout);

  Future<void> dispose() async {
    await _eventsSub.cancel();
    await service.dispose();
    await tap.close();
    await server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('connection reset retries only the failed chunk and succeeds', () async {
    final h = await _Harness.boot(finalTimeout: const Duration(seconds: 3));
    addTearDown(h.dispose);
    h.server.transcriptionDropConnection = (upload) => upload.index == 0;
    h.server.transcriptionText = (_) => '重试成功';

    h.service.startTake(712);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();

    final finalEvent = h.nextFinal(timeout: const Duration(seconds: 4));
    h.service.stopTake(712);
    await waitUntil(
      () => h.partials.any((event) => event.text == '重试成功'),
      timeout: const Duration(seconds: 3),
      reason: 'retry succeeded after connection reset',
    );
    final result = await finalEvent;

    expect(result.text, '重试成功');
    expect(h.server.batches, hasLength(2));
    expect(h.errors, isEmpty);
    expect(
      h.logs.any((line) => line.contains('第 2 次尝试')),
      isTrue,
      reason: 'retry attempts are logged',
    );
  });

  test('5xx retries only the tail chunk after the first chunk succeeded', () async {
    final h = await _Harness.boot(finalTimeout: const Duration(seconds: 4));
    addTearDown(h.dispose);
    h.server.transcriptionStatusFor = (upload) =>
        upload.index == 1 ? 500 : 200;
    h.server.transcriptionText = (upload) =>
        upload.index == 0 ? '第一块' : '尾块';

    h.service.startTake(713);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(500));
    await h.tap.drainAndWaitForReconnect();
    await waitUntil(
      () => h.server.batches.length == 1,
      timeout: const Duration(seconds: 3),
      reason: 'first chunk uploaded',
    );
    await waitUntil(
      () => h.partials.any((event) => event.text == '第一块'),
      reason: 'first chunk partial',
    );

    await h.tap.write(pcm16(400));
    await h.tap.drainAndWaitForReconnect();
    final finalEvent = h.nextFinal(timeout: const Duration(seconds: 4));
    h.service.stopTake(713);
    final result = await finalEvent;

    expect(result.text, '第一块尾块');
    expect(
      h.server.batches,
      hasLength(3),
      reason: 'first chunk once + tail chunk retried once',
    );
    expect(h.errors, isEmpty);
  });

  test('401 is never retried and ends the take without final', () async {
    final h = await _Harness.boot();
    addTearDown(h.dispose);
    h.server.transcriptionStatus = 401;

    h.service.startTake(714);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();

    final error = await h.nextError();
    expect(error.code, 'auth_failed');
    expect(error.takeToken, 714);
    expect(h.server.batches, hasLength(1), reason: 'auth failures are not retried');
    expect(h.server.transcriptionRequests, 1);
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.failed,
      reason: 'auth failure health',
    );
    expect(h.finals, isEmpty);

    h.service.stopTake(714);
    await Future<void>.delayed(Duration.zero);
    expect(h.finals, isEmpty);
  });

  test('final aborts the in-flight chunk and ignores its late success', () async {
    final client = _GatedUploadClient();
    addTearDown(client.releaseAll);
    final h = await _Harness.boot(
      httpClient: client,
      finalTimeout: const Duration(milliseconds: 200),
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(h.dispose);

    h.service.startTake(715);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();

    final finalEvent = h.nextFinal(timeout: const Duration(seconds: 3));
    h.service.stopTake(715);
    await waitUntil(
      () => client.uploads.isNotEmpty,
      reason: 'tail chunk upload started',
    );
    final result = await finalEvent;
    expect(result.text, '');
    expect(client.uploads, hasLength(1));
    await waitUntil(
      () => client.uploads.single.isAborted,
      timeout: const Duration(seconds: 1),
      reason: 'final aborts the in-flight abort token',
    );

    client.release(client.uploads.single, '迟到文本');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(
      h.partials.where((event) => (event.text ?? '').contains('迟到文本')),
      isEmpty,
      reason: 'late success must not emit a partial after final',
    );
    expect(h.errors, isEmpty);
    expect(h.finals, hasLength(1));
  });

  test('final ignores a late chunk failure without error events', () async {
    final client = _GatedUploadClient();
    addTearDown(client.releaseAll);
    final h = await _Harness.boot(
      httpClient: client,
      finalTimeout: const Duration(milliseconds: 200),
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(h.dispose);

    h.service.startTake(716);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();

    final finalEvent = h.nextFinal(timeout: const Duration(seconds: 3));
    h.service.stopTake(716);
    await waitUntil(
      () => client.uploads.isNotEmpty,
      reason: 'tail chunk upload started',
    );
    await finalEvent;

    client.releaseError(
      client.uploads.single,
      const AsrTransportException(AsrTransportFailure.network, 'late failure'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(h.partials, isEmpty);
    expect(h.errors, isEmpty, reason: 'late failure must not emit after final');
    expect(h.finals, hasLength(1));
  });

  test('AsrLocalClient.upload forwards the abort token', () async {
    final recording = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '你好',
    );
    final service = AsrService.forTesting(
      pcmPort: 0,
      settingsLoader: () async => const AsrSettings(baseUrl: 'http://127.0.0.1:9'),
      secretStore: RecordingSecretStore(initial: 'stored-key'),
      httpClient: recording,
      logSink: (_) {},
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    final open = await service.openLocalTranscription();
    expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
    final abort = AsrRequestAbort();
    final text = await open.client!.upload(Uint8List(44), abort: abort);

    expect(text, '你好');
    expect(recording.uploads, hasLength(1));
    expect(recording.lastAbort, same(abort));
  });
}
