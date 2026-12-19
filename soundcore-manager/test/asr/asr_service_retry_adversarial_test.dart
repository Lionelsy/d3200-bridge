// Adversarial batch-service timing and retry coverage:
//   * connection reset on the tail chunk twice before succeeding;
//   * a transient retry answered with auth failure ends the take once with no
//     third request and no final event;
//   * finalization during a long Retry-After backoff cancels the backoff timer
//     and leaves no late request/error/partial;
//   * stopping the service during a retry backoff cancels the timer promptly;
//   * testTranscription stays single-attempt even with a retry policy
//     configured on the service;
//   * AsrLocalClient.upload forwards the abort token and preserves the WAV.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';
import '../support/timer_probe.dart';

class _BatchHarness {
  _BatchHarness(this.service, this.server, this.tap, this.logs) {
    _eventsSub = service.events.listen(events.add);
  }

  static Future<_BatchHarness> boot({
    Duration finalTimeout = const Duration(seconds: 3),
    AsrRetryPolicy retryPolicy = const AsrRetryPolicy(
      maxAttempts: 3,
      baseDelay: Duration(milliseconds: 10),
      maxDelay: Duration(milliseconds: 50),
    ),
  }) async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final logs = <String>[];
    final service = AsrService.forTesting(
      settingsLoader: () async => AsrSettings(
        enabled: true,
        baseUrl: server.baseUrl,
        mode: AsrMode.batch,
        chunkSeconds: 1,
        timeoutMs: 3000,
      ),
      settingsSaver: (_) async {},
      secretStore: MemoryAsrSecretStore(),
      pcmPort: tap.port,
      tailDrain: Duration.zero,
      finalTimeout: finalTimeout,
      retryPolicy: retryPolicy,
      logSink: logs.add,
    );
    final harness = _BatchHarness(service, server, tap, logs);
    final availability = await service.probe();
    if (!availability.available) {
      fail('probe failed: ${availability.reason}');
    }
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'batch session ready',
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

const _testRetryPolicy = AsrRetryPolicy(
  maxAttempts: 3,
  baseDelay: Duration(milliseconds: 10),
  maxDelay: Duration(milliseconds: 50),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('tail chunk survives two connection resets before succeeding', () async {
    final h = await _BatchHarness.boot(
      finalTimeout: const Duration(seconds: 4),
    );
    addTearDown(h.dispose);
    h.server.transcriptionDropConnection =
        (upload) => upload.index == 1 || upload.index == 2;
    h.server.transcriptionText =
        (upload) => upload.index == 0 ? '第一块' : '尾块';

    h.service.startTake(701);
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
      timeout: const Duration(seconds: 2),
      reason: 'first chunk partial',
    );

    await h.tap.write(pcm16(400));
    await h.tap.drainAndWaitForReconnect();
    final finalEvent = h.nextFinal(timeout: const Duration(seconds: 5));
    h.service.stopTake(701);
    final result = await finalEvent;

    expect(result.text, '第一块尾块');
    expect(h.server.batches, hasLength(4));
    expect(h.server.transcriptionRequests, 4);
    expect(h.errors, isEmpty);
  });

  test('a retry answered with auth failure stops immediately without final', () async {
    final h = await _BatchHarness.boot(
      finalTimeout: const Duration(seconds: 3),
    );
    addTearDown(h.dispose);
    h.server.transcriptionStatusFor =
        (upload) => upload.index == 0 ? 429 : 401;

    h.service.startTake(702);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();

    final errorEvent = h.nextError(timeout: const Duration(seconds: 4));
    h.service.stopTake(702);
    final error = await errorEvent;

    expect(error.code, 'auth_failed');
    expect(error.takeToken, 702);
    expect(h.server.transcriptionRequests, 2);
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.failed,
      reason: 'auth failure health',
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(h.server.transcriptionRequests, 2);
    expect(h.finals, isEmpty);
    expect(h.errors, hasLength(1));
  });

  test('final during a long retry backoff cancels the timer and leaves no late request', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    server.transcriptionStatus = 429;
    server.transcriptionRetryAfter = '5';
    final probe = TimerProbe();
    AsrService? service;
    addTearDown(() async {
      try {
        await service?.dispose();
      } catch (_) {}
      try {
        await tap.close();
      } catch (_) {}
      try {
        await server.close();
      } catch (_) {}
      probe.cancelAll();
    });

    await probe.run(() async {
      service = AsrService.forTesting(
        settingsLoader: () async => AsrSettings(
          enabled: true,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
          chunkSeconds: 1,
          timeoutMs: 3000,
        ),
        settingsSaver: (_) async {},
        secretStore: MemoryAsrSecretStore(),
        pcmPort: tap.port,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(milliseconds: 200),
        retryPolicy: _testRetryPolicy,
        logSink: (_) {},
      );
      final availability = await service!.probe();
      expect(availability.available, isTrue, reason: availability.reason);
      service!.start();
      await waitUntil(
        () => service!.health.value == AsrServiceHealth.ready,
        reason: 'batch session ready',
      );
      final events = <AsrEvent>[];
      final sub = service!.events.listen(events.add);
      final finalFuture = service!.events
          .firstWhere((event) => event.isFinal)
          .timeout(const Duration(seconds: 3));
      service!.startTake(703);
      await tap.waitForClients(1);
      await tap.write(pcm16(300));
      await tap.drainAndWaitForReconnect();

      final stopwatch = Stopwatch()..start();
      service!.stopTake(703);
      final finalEvent = await finalFuture;
      stopwatch.stop();

      expect(finalEvent.text, '');
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      await waitUntil(
        () => server.transcriptionRequests >= 1,
        timeout: const Duration(seconds: 2),
        reason: 'tail upload started',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.transcriptionRequests, 1);
      expect(events.where((event) => event.isError), isEmpty);
      expect(events.where((event) => event.isPartial), isEmpty);
      expect(
        probe.activeTimers,
        isEmpty,
        reason: 'retry backoff timer must be cancelled after final',
      );
      await sub.cancel();
    });
  });

  test('stopping the service during a retry backoff cancels the timer promptly', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    server.transcriptionStatus = 429;
    server.transcriptionRetryAfter = '5';
    final probe = TimerProbe();
    AsrService? service;
    addTearDown(() async {
      try {
        await service?.dispose();
      } catch (_) {}
      try {
        await tap.close();
      } catch (_) {}
      try {
        await server.close();
      } catch (_) {}
      probe.cancelAll();
    });

    await probe.run(() async {
      service = AsrService.forTesting(
        settingsLoader: () async => AsrSettings(
          enabled: true,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
          chunkSeconds: 1,
          timeoutMs: 3000,
        ),
        settingsSaver: (_) async {},
        secretStore: MemoryAsrSecretStore(),
        pcmPort: tap.port,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 2),
        retryPolicy: _testRetryPolicy,
        logSink: (_) {},
      );
      final availability = await service!.probe();
      expect(availability.available, isTrue, reason: availability.reason);
      service!.start();
      await waitUntil(
        () => service!.health.value == AsrServiceHealth.ready,
        reason: 'batch session ready',
      );
      final events = <AsrEvent>[];
      final sub = service!.events.listen(events.add);
      service!.startTake(704);
      await tap.waitForClients(1);
      await tap.write(pcm16(500));
      await tap.drainAndWaitForReconnect();
      await waitUntil(
        () => server.transcriptionRequests >= 1,
        timeout: const Duration(seconds: 4),
        reason: 'chunk upload started',
      );

      final stopwatch = Stopwatch()..start();
      await service!.stop().timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.transcriptionRequests, 1);
      expect(events.where((event) => event.isFinal), isEmpty);
      expect(events.where((event) => event.isError), isEmpty);
      expect(
        probe.activeTimers,
        isEmpty,
        reason: 'abort must cancel the retry backoff timer',
      );
      await sub.cancel();
    });
  });

  test('testTranscription remains single-attempt with a retry policy configured', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    server.transcriptionStatus = 500;
    final service = AsrService.forTesting(
      pcmPort: 0,
      settingsLoader: () async => const AsrSettings(baseUrl: 'http://127.0.0.1:9'),
      secretStore: RecordingSecretStore(initial: 'stored-key'),
      retryPolicy: _testRetryPolicy,
      logSink: (_) {},
    );
    addTearDown(service.dispose);

    final result = await service.testTranscription(
      baseUrl: server.baseUrl,
      model: 'm',
      language: 'zh',
      timeoutMs: 3000,
      apiKey: 'form-key',
    );

    expect(result.kind, AsrTranscriptionTestKind.httpFailure);
    expect(result.statusCode, 500);
    expect(server.transcriptionRequests, 1);
  });

  test('AsrLocalClient.upload forwards the abort token and exact WAV bytes', () async {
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
    final wav = Uint8List.fromList([1, 2, 3, 4, 5]);
    final text = await open.client!.upload(wav, abort: abort);

    expect(text, '你好');
    expect(recording.uploads, hasLength(1));
    expect(recording.uploads.single.wav, wav);
    expect(recording.lastAbort, same(abort));
  });
}
