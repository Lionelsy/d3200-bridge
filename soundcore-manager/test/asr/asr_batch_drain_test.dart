// ASR 批量模式（multipart）的停止排空契约。
//
// 实时录音结束时，设备 → App 的链路本身落后约 1–1.5 s，最后 0.3–0.5 s 的
// 话音通常还在本地缓冲区里；同时弱网/慢服务下，前面已触发的分块可能仍排队
// 等待上传。停止必须在有界预算内把「在途 + 已排队 + 本地尾部」全部上传并
// 拼接，final 文本不能缺结尾；预算耗尽时也必须用已收到的文本兜底返回，
// 不能挂死录音结束路径。
//
// 本文件用「服务端逐个放行」的注入式 HTTP 客户端代替真实网络：每个
// transcribeWav 都返回一个由测试完成的 Future，所以「慢服务」是确定性的，
// 不依赖 sleep 或真实延迟。音频仍走真实 loopback 的假 PcmTap（port 0）。
//
// 覆盖：
//   1. 停止时：在途分块 + 已排队分块 + 本地尾部按顺序上传，final 含结尾；
//   2. 停止排空超时：final 在 finalTimeout 预算内用已收到文本兜底，不挂死。
//
// 有界待发队列（队列上限 + 淘汰最旧未发分块）的用例在
// asr_batch_queue_bound_test.dart，那里会注入队列上限。

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart' show FakePcmTap, waitUntil;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('batch 停止排空', () {
    test('在途分块、已排队分块与本地尾部按序上传，final 含结尾话音', () async {
      final h = await _Harness.boot(finalTimeout: const Duration(seconds: 3));
      addTearDown(h.dispose);

      h.service.startTake(701);
      await h.tap.waitForClients(1);

      // 第 1 块：0.5 s 音频在第一个分块周期（chunkSeconds=1）被上传。
      // 服务端暂不放行，模拟仍在途的请求。
      await h.tap.write(_pcm(500, 1000));
      await waitUntil(() => h.client.uploads.length == 1, reason: '第一块开始上传');
      final first = h.client.uploads[0];
      expect(first.marker, 1000, reason: '第一块只含第一段音频');

      // 放行第 1 块后立刻写入第 2 段音频；下一拍把它作为第 2 块上传，
      // 但暂不放行——它此时排在 _postChain 里等待前一块完成。
      h.client.release(first, '第一段');
      await h.tap.write(_pcm(500, 2000));
      await waitUntil(
        () => h.client.uploads.length == 2,
        reason: '第二块开始上传（排在已排队的链上）',
      );
      final second = h.client.uploads[1];
      expect(second.marker, 2000, reason: '第二块只含第二段音频');

      // 尾块：0.4 s（非整秒）。它还在本地缓冲里，stop 必须补成最后一块。
      await h.tap.write(_pcm(400, 4000));
      // 确定性屏障：FIN 排在尾块字节之后，会话重连成功即证明尾块已被读入
      // 本地缓冲（不靠固定 sleep 猜时序）。
      await h.tap.drainAndWaitForReconnect();

      final stopwatch = Stopwatch()..start();
      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 5));
      h.service.stopTake(701);

      // 放行在途的第 2 块后，尾块必须作为第 3 块上传（顺序不颠倒）。
      h.client.release(second, '第二段');
      await waitUntil(
        () => h.client.uploads.length == 3,
        reason: '尾块在 stop 后被补成最后一块',
      );
      final tail = h.client.uploads[2];
      expect(tail.marker, 4000, reason: '尾块携带的是停止前最后的 0.4 s 音频');
      h.client.release(tail, '结尾');

      final result = await finalEvent;
      stopwatch.stop();

      expect(
        result.text,
        '第一段第二段结尾',
        reason: 'final 必须按上传顺序拼接全部块，并包含尾部话音（不截断结尾）',
      );
      expect(h.client.uploads, hasLength(3), reason: '两块周期音频 + 一块尾部音频，恰好三次上传');
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 4)),
        reason: '排空在 finalTimeout 预算内完成，stop 不额外挂起',
      );
      expect(h.finals, hasLength(1), reason: '一次 take 只发布一次 final');
    });

    test('停止排空超时：final 在预算内用已收到文本兜底，不挂死', () async {
      final h = await _Harness.boot(
        finalTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(h.dispose);

      h.service.startTake(702);
      await h.tap.waitForClients(1);

      // 第 1 块成功返回，已有可兜底的文本。
      await h.tap.write(_pcm(500, 1000));
      await waitUntil(() => h.client.uploads.length == 1, reason: '第一块开始上传');
      h.client.release(h.client.uploads[0], '已收到');
      await waitUntil(
        () => h.partials.any((event) => event.text == '已收到'),
        reason: '第一块的文本已作为 partial 上屏',
      );

      // 尾块上传被服务端无限期挂起：stop 只能用已收到的文本收尾，
      // 但必须在 finalTimeout 预算内返回，不能一直等这个分块。
      await h.tap.write(_pcm(400, 4000));
      await h.tap.drainAndWaitForReconnect();
      final stopwatch = Stopwatch()..start();
      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 4));
      h.service.stopTake(702);
      await waitUntil(
        () => h.client.uploads.length == 2,
        reason: '尾块已发起上传（随后被挂起）',
      );
      final result = await finalEvent;
      stopwatch.stop();

      expect(result.text, '已收到', reason: '排空超时用已累积文本兜底，不吞掉已经拿到的识别结果');
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: '预算耗尽后立即收尾（200 ms 预算 + 调度余量），绝不无限挂死',
      );
      expect(
        h.client.uploads[1].gate.isCompleted,
        isFalse,
        reason: 'final 发出时挂起的尾块仍未被服务端接受',
      );
      expect(h.finals, hasLength(1));

      // 收尾：放行挂起的请求，避免测试进程留下未完成的 Future。
      h.client.release(h.client.uploads[1], '迟到的尾块');
    });
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

/// 48 kHz PCM16 mono 恒定电平：分块内容可凭首个样本值识别。
///
/// 重采样后恒定电平保持原值（滤波器系数归一化），因此 WAV 里的样本值就是
/// 测试写入的 [level]，用于断言「哪一块被上传/被淘汰」。
Uint8List _pcm(int milliseconds, int level) {
  final samples = 48000 * milliseconds ~/ 1000;
  final bytes = Uint8List(samples * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < samples; i++) {
    view.setInt16(i * 2, level, Endian.little);
  }
  return bytes;
}

/// 16 kHz WAV 中段的样本值（避开重采样滤波器的起始过渡）。
int _markerOf(List<int> wavBytes) {
  final bytes = Uint8List.fromList(wavBytes);
  // 44 字节 RIFF 头 + 200 个输出样本（16 kHz 下约 12.5 ms）之后。
  return ByteData.sublistView(bytes).getInt16(44 + 200 * 2, Endian.little);
}

/// 一次被测试握在手里的批量上传。
class _Upload {
  _Upload({required this.marker});

  final int marker;
  final Completer<String> gate = Completer<String>();
}

/// 逐个放行的注入式 HTTP 客户端：probe 一律 200，转写请求由测试完成。
class _ControlledHttpClient extends AsrHttpClient {
  final List<_Upload> uploads = <_Upload>[];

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
    final upload = _Upload(marker: _markerOf(wavBytes));
    uploads.add(upload);
    return upload.gate.future;
  }

  void release(_Upload upload, String text) {
    if (!upload.gate.isCompleted) upload.gate.complete(text);
  }
}

/// 一个被测服务 + 假 PcmTap + 可控客户端 + 事件记录。
class _Harness {
  _Harness(this.service, this.tap, this.client, this.logs) {
    _eventsSub = service.events.listen(events.add);
  }

  static Future<_Harness> boot({
    Duration finalTimeout = const Duration(seconds: 3),
  }) async {
    final tap = await FakePcmTap.start();
    final client = _ControlledHttpClient();
    final logs = <String>[];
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
      finalTimeout: finalTimeout,
      logSink: logs.add,
    );
    final availability = await service.probe();
    if (!availability.available) {
      fail('probe 失败：${availability.reason}');
    }
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ASR 批量会话就绪',
    );
    return _Harness(service, tap, client, logs);
  }

  final AsrService service;
  final FakePcmTap tap;
  final _ControlledHttpClient client;
  final List<String> logs;
  final List<AsrEvent> events = <AsrEvent>[];
  late final StreamSubscription<AsrEvent> _eventsSub;

  List<AsrEvent> get partials =>
      events.where((event) => event.isPartial).toList(growable: false);
  List<AsrEvent> get finals =>
      events.where((event) => event.isFinal).toList(growable: false);

  Future<AsrEvent> nextFinal({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isFinal).timeout(timeout);

  Future<void> dispose() async {
    await _eventsSub.cancel();
    for (final upload in client.uploads) {
      client.release(upload, '收尾');
    }
    await service.dispose();
    await tap.close();
  }
}
