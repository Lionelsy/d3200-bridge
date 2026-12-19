// ASR 服务的两项稳定性契约：并发保存串行化、会话中止后立即静默。
//
// 1. 设置页允许连点「保存」。每次保存都要写同名 `asr_settings.json`（tmp + rename），
//    并发执行会互相覆盖文件与内存状态：后一次可能 rename 一个已被前一次 rename 走的
//    tmp 文件而失败，落盘内容也不再是最后一次保存。`applySettings` 必须把整个操作排队。
//
// 2. 停止/销毁 ASR 服务会 abort 每个 take 会话。abort 之后的任何 await 点都不得再
//    把在途请求的结果当作 partial/final 发出，也不得让本地 final 兜底在超时后「补发」
//    一次已经作废的 final；Setings 关闭开关或退出 App 时用户不应收到迟到文本。
//
// 不连真实 127.0.0.1:17890：PcmTap 用 port 0 的假服务，HTTP 用注入客户端或假服务。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // 本文件要连自己的 loopback 假服务；flutter_test 默认的 mock HttpClient
    // 会对所有请求回 400。
    HttpOverrides.global = null;
  });

  group('applySettings 串行化', () {
    test('处于挂起状态的保存不会与下一次保存并发落盘，最终状态是最后一次保存', () async {
      final firstStarted = Completer<void>();
      final releaseFirst = Completer<void>();
      final saved = <AsrSettings>[];
      var inFlight = 0;
      var overlapped = false;

      Future<void> saver(AsrSettings settings) async {
        inFlight++;
        if (inFlight > 1) overlapped = true;
        saved.add(settings);
        if (saved.length == 1) {
          firstStarted.complete();
          await releaseFirst.future;
        }
        inFlight--;
      }

      final service = AsrService.forTesting(settingsSaver: saver);
      addTearDown(service.dispose);

      final first = service.applySettings(
        const AsrSettings(baseUrl: 'http://127.0.0.1:9001'),
      );
      await firstStarted.future.timeout(const Duration(seconds: 2));

      final second = service.applySettings(
        const AsrSettings(baseUrl: 'http://127.0.0.1:9002'),
      );
      // 给第二次调用充分的机会去抢跑：串行实现下它必须还停在队列里。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        saved,
        hasLength(1),
        reason: '第一次保存还没结束时，第二次不得并发落盘（两次都写同名 tmp 文件）',
      );

      releaseFirst.complete();
      final results = await Future.wait([first, second])
          .timeout(const Duration(seconds: 5));

      expect(overlapped, isFalse, reason: 'settingsSaver 不得被并发调用');
      expect(saved.map((settings) => settings.baseUrl).toList(), [
        'http://127.0.0.1:9001',
        'http://127.0.0.1:9002',
      ], reason: '落盘顺序必须与调用顺序一致');
      expect(results.every((result) => result.ok), isTrue);
      expect(
        service.settings.baseUrl,
        'http://127.0.0.1:9002',
        reason: '最终内存状态必须来自最后一次保存',
      );
    });

    test('两次快速保存共享同名 tmp 文件时，落盘内容仍是最后一次保存', () async {
      final dir = await Directory.systemTemp.createTemp('anker_asr_save_race_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final target = File('${dir.path}/asr_settings.json');
      final temporary = File('${target.path}.tmp');

      // 与真实 AsrSettingsStore 相同的写入方式：tmp + rename。
      Future<void> saver(AsrSettings settings) async {
        await temporary.writeAsString(
          jsonEncode(settings.toJson()),
          flush: true,
        );
        // 拉大重叠窗口：慢磁盘上的文件 I/O 本来就可能跨过下一次保存。
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await temporary.rename(target.path);
      }

      final service = AsrService.forTesting(settingsSaver: saver);
      addTearDown(service.dispose);

      final results = await Future.wait([
        service.applySettings(
          const AsrSettings(baseUrl: 'http://127.0.0.1:9011'),
        ),
        service.applySettings(
          const AsrSettings(baseUrl: 'http://127.0.0.1:9012'),
        ),
      ]).timeout(const Duration(seconds: 5));

      expect(results.map((result) => result.ok).toList(), [
        true,
        true,
      ], reason: '两次保存都必须成功；并发写同一个 tmp 会让后一次 rename 失败');
      final decoded = AsrSettings.fromJson(
        jsonDecode(await target.readAsString()),
      );
      expect(
        decoded.baseUrl,
        'http://127.0.0.1:9012',
        reason: '落盘内容必须是最后一次保存，不能被前一次覆盖',
      );
    });
  });

  group('会话中止', () {
    test('批量上传在途时停止服务：迟到结果不再产生 partial/final，也不再上传尾块', () async {
      final tap = await FakePcmTap.start();
      addTearDown(tap.close);
      final client = _GatedUploadClient();
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:9',
          mode: AsrMode.batch,
          chunkSeconds: 1,
          timeoutMs: 3000,
        ),
        httpClient: client,
        pcmPort: tap.port,
        // 足够长：只有 abort 能结束这次会话，超时兜底不是本用例的出口。
        finalTimeout: const Duration(seconds: 10),
      );
      addTearDown(service.dispose);

      final events = <AsrEvent>[];
      final subscription = service.events.listen(events.add);
      addTearDown(subscription.cancel);

      final availability = await service.probe();
      expect(availability.available, isTrue, reason: availability.reason);
      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.ready,
        reason: '批量会话就绪',
      );

      service.startTake(902);
      await tap.waitForClients(1);

      // 第一块进入在途上传（服务端不放行）。
      await tap.write(pcm16(500));
      await waitUntil(() => client.uploads.length == 1, reason: '第一块开始上传');
      // 尾块留在本地缓冲里（分块定时器随停止一起取消，不会单独上传）。
      await tap.write(pcm16(400));
      await tap.drainAndWaitForReconnect();

      final stopwatch = Stopwatch()..start();
      service.stopTake(902);
      await service.stop();
      stopwatch.stop();
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: '停止服务不得等待在途上传',
      );

      // 放行在途上传：abort 之后的续体必须立刻静默，而不是把结果当替身文本发出。
      client.release(client.uploads.single, '迟到的转写结果');
      await Future<void>.delayed(const Duration(milliseconds: 400));

      final leaked = events
          .where(
            (event) =>
                event.takeToken == 902 && (event.isPartial || event.isFinal),
          )
          .toList();
      expect(leaked, isEmpty, reason: '已中止的会话不得再发 partial/final（含本地兜底 final）');
      expect(client.uploads, hasLength(1), reason: '中止后不得再把本地尾块排入上传队列');
    });

    test('服务端不给 final 时停止：中止不会等到超时兜底才误发 final', () async {
      final server = await FakeAsrServer.start();
      // 服务端收到 stop 后什么都不回：唯一的 final 只能来自客户端兜底。
      server.sendFinalOnStop = false;
      addTearDown(server.close);
      final tap = await FakePcmTap.start();
      addTearDown(tap.close);

      final service = AsrService.forTesting(
        settingsLoader: () async => AsrSettings(
          enabled: true,
          baseUrl: server.baseUrl,
          mode: AsrMode.stream,
          timeoutMs: 3000,
        ),
        pcmPort: tap.port,
        // 兜底等待故意设短：如果客户端只是等满兜底超时才收尾，这个 final 会在
        // 800 ms 后出现，从而落进下面的观察窗口。
        finalTimeout: const Duration(milliseconds: 800),
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final events = <AsrEvent>[];
      final subscription = service.events.listen(events.add);
      addTearDown(subscription.cancel);

      final availability = await service.probe();
      expect(availability.available, isTrue, reason: availability.reason);
      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.ready,
        reason: '流式会话就绪',
      );

      service.startTake(901);
      await waitUntil(() => server.streams.isNotEmpty, reason: 'WS 会话建立');
      final session = server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));

      // 让 stopTake 真正进入「等 final」阶段，再 abort 整个服务。
      service.stopTake(901);
      await session.stopped.future.timeout(const Duration(seconds: 3));
      final stopwatch = Stopwatch()..start();
      await service.stop();
      stopwatch.stop();
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'abort 不应等待 final 超时',
      );

      // 跨过兜底超时窗口：中止的会话不得补发 final。
      await Future<void>.delayed(const Duration(milliseconds: 1400));

      expect(
        events.where((event) => event.isFinal).toList(),
        isEmpty,
        reason: '会话已中止，不得再发出 final（普通关闭也不应产生空的迟到 final）',
      );
      expect(
        events.where((event) => event.takeToken == 901).toList(),
        isEmpty,
        reason: '中止的 take 不应产生任何事件',
      );
    });
  });
}

/// 逐个放行的注入式 HTTP 客户端：probe 一律 200，转写请求由测试完成。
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
    Object? abort,
  }) {
    final upload = _GatedUpload();
    uploads.add(upload);
    return upload.gate.future;
  }

  void release(_GatedUpload upload, String text) {
    if (!upload.gate.isCompleted) upload.gate.complete(text);
  }
}

class _GatedUpload {
  final Completer<String> gate = Completer<String>();
}
