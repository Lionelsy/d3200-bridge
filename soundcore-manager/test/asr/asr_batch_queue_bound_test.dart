// ASR 批量模式：有界待发队列。
//
// 批量模式每个分块周期触发一次上传，上传是串行的。弱网/服务端慢时，后续
// 分块会排在前面分块之后等待；没有上限时这些 48 kHz PCM 分块会无限堆积
// （每秒约 96 KB），长录音足以把进程内存拖垮。批量模式必须有一个明确的、
// 可测试注入的待发队列上限：超过上限时淘汰最旧的「尚未开始上传」的分块
// 并记日志（Release 可见），已发出的请求不受影响；停止时尾部音频不能被
// 更旧的排队分块饿死。
//
// 本文件依赖的测试 seam：
//   AsrService.forTesting(maxBatchPendingChunks: N)
//   AsrService.defaultMaxBatchPendingChunks
// 语义：上限约束待发队列（已排队但尚未开始上传的分块）；已经在飞的请求
// 不得被淘汰（它已经开始上传，不能撤销）。默认值必须是有界的小整数。
//
// 时序：分块周期由生产代码的分块定时器驱动（chunkSeconds 最小 1 s），待发
// 队列内部没有可观测的入队事件；因此「让定时器再跑过一个周期」用带余量的
// 窗口等待表达，其余所有等待仍是条件等待，不赌具体时序。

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

  group('batch 待发队列有界', () {
    test('慢服务超过上限：最旧的未发分块被淘汰，最新的分块与尾块仍上传', () async {
      final h = await _Harness.boot(
        maxBatchPendingChunks: 1,
        finalTimeout: const Duration(seconds: 2),
      );
      addTearDown(h.dispose);

      h.service.startTake(801);
      await h.tap.waitForClients(1);

      // 第 1 块在途并挂起：后续分块只能在队列里等，队列深度才可能增长。
      await h.tap.write(_pcm(500, 1000));
      await waitUntil(
        () => h.client.uploads.length == 1,
        reason: '第一块开始上传（随后挂起）',
      );
      final first = h.client.uploads[0];
      expect(first.marker, 1000);

      // 第 2 段音频交给下一个分块周期：队列 1/1。
      await h.tap.write(_pcm(500, 2000));
      await _waitForChunkWindows(1);
      // 第 3 段音频交给再下一个分块周期：队列超限，最旧的未发分块
      // （第 2 段）必须被淘汰，队列回到 1/1（第 3 段）。
      await h.tap.write(_pcm(500, 3000));
      final dropSeen = await _waitForQueueDropLog(
        h.logs,
        timeout: const Duration(seconds: 4),
      );

      // 停止前写入尾块；FIN 屏障证明会话已把它读入本地缓冲。
      await h.tap.write(_pcm(400, 4000));
      await h.tap.drainAndWaitForReconnect();

      // 放行在途的第 1 块；之后的新上传全部自动放行，验证队列的有界性
      // 只体现为「更旧的排队分块被淘汰」，不会把 stop 卡住。
      h.client.autoReleaseBudget = 10;
      h.client.release(first, _textFor(1000));
      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 6));
      h.service.stopTake(801);
      final result = await finalEvent;

      final markers = h.client.uploads
          .map((upload) => upload.marker)
          .toList(growable: false);
      expect(dropSeen, isTrue, reason: '队列超限必须留下淘汰日志（Release 下也能从日志解释丢块）');
      expect(
        markers,
        isNot(contains(2000)),
        reason: '超过上限时淘汰的是最旧的未发分块：第 2 段不得上传',
      );
      expect(markers.first, 1000, reason: '已发出的请求不受淘汰影响');
      expect(markers.last, 4000, reason: '尾块仍然上传（淘汰不能把结尾话音挤掉）');
      expect(
        markers.length,
        lessThanOrEqualTo(3),
        reason: '上限 1：在途 1 块 + 待发最多 1 块 + 尾块，上传数必须有界',
      );
      expect(result.text, endsWith('结尾'), reason: 'final 含结尾话音');
      expect(result.text, contains('第一段'), reason: '已识别的文本不会因为淘汰而丢失');
    });

    test('停止时队列已满：尾块不被更旧的排队分块饿死（排空预算内）', () async {
      final h = await _Harness.boot(
        maxBatchPendingChunks: 1,
        finalTimeout: const Duration(seconds: 1),
      );
      addTearDown(h.dispose);

      h.service.startTake(802);
      await h.tap.waitForClients(1);

      // 在途 1 块 + 队列 1 块 + 队列超限后的 1 块：停止时仍有更旧的
      // 待发分块排在尾块前面（未修复时排 3 块，远超上限）。
      await h.tap.write(_pcm(500, 1000));
      await waitUntil(
        () => h.client.uploads.length == 1,
        reason: '第一块开始上传（随后挂起）',
      );
      final first = h.client.uploads[0];
      await h.tap.write(_pcm(500, 2000));
      await _waitForChunkWindows(1);
      await h.tap.write(_pcm(500, 3000));
      await _waitForChunkWindows(1);

      // 尾块：停止前写入，FIN 屏障证明已被读入会话缓冲。
      await h.tap.write(_pcm(400, 4000));
      await h.tap.drainAndWaitForReconnect();

      // 停止后最多只放行「在途 1 块 + 队列上限 1 块 + 尾块」中的新上传：
      // 上限为 1 时，除在途块之外最多 2 个请求（队列里剩下的 1 块和尾块）。
      // 未修复的无界队列会排出第 2、第 3 段，尾块排在它们之后，预算耗尽，
      // final 缺少结尾。
      h.client.autoReleaseBudget = 2;
      final stopwatch = Stopwatch()..start();
      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 8));
      h.service.stopTake(802);
      h.client.release(first, _textFor(1000));
      final result = await finalEvent;
      stopwatch.stop();

      expect(
        result.text,
        endsWith('结尾'),
        reason:
            '队列已满时停止，尾块必须在排空预算内上传并拼进 final，'
            '不能被更旧的排队分块饿死',
      );
      expect(result.text, contains('第一段'), reason: '已识别的文本必须保留');
      expect(
        h.client.uploads.length,
        lessThanOrEqualTo(4),
        reason:
            '停止排空只允许有界的上传数量（在途 1 + 队列 1 + 尾块 1 + '
            '容差 1），不得把全部积压都排队上传',
      );
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 4)),
        reason: '排空预算（finalTimeout）耗尽后必须收尾，不挂死',
      );
    });

    test('生产默认上限有界：不会无限排队', () {
      // 显式钉住默认值的存在与量级：默认值无限大等于没有上限。
      expect(
        AsrService.defaultMaxBatchPendingChunks,
        greaterThanOrEqualTo(2),
        reason: '默认上限至少允许一个在途请求之外的排队空间',
      );
      expect(
        AsrService.defaultMaxBatchPendingChunks,
        lessThanOrEqualTo(64),
        reason: '默认上限必须是有界的小值，防止长录音弱网下内存无界增长',
      );
    });
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

/// 48 kHz PCM16 mono 恒定电平：分块内容可凭样本值识别。
Uint8List _pcm(int milliseconds, int level) {
  final samples = 48000 * milliseconds ~/ 1000;
  final bytes = Uint8List(samples * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < samples; i++) {
    view.setInt16(i * 2, level, Endian.little);
  }
  return bytes;
}

/// 16 kHz WAV 中段的样本值（避开重采样滤波器起始过渡）。
int _markerOf(List<int> wavBytes) {
  final bytes = Uint8List.fromList(wavBytes);
  return ByteData.sublistView(bytes).getInt16(44 + 200 * 2, Endian.little);
}

String _textFor(int marker) => switch (marker) {
  1000 => '第一段',
  2000 => '第二段',
  3000 => '第三段',
  4000 => '结尾',
  _ => '块$marker',
};

/// 等生产分块定时器再跑过 [windows] 个周期（chunkSeconds = 1 s）。
///
/// 队列入队没有可观测事件；每个窗口留 400 ms 余量，随后的断言仍全部是
/// 条件等待。这是对生产节拍的对齐，不是对断言结果的猜测。
Future<void> _waitForChunkWindows(int windows) =>
    Future<void>.delayed(Duration(milliseconds: 1400 * windows));

/// 等待队列超限的淘汰日志；命中返回 true，超时返回 false（由断言报告）。
Future<bool> _waitForQueueDropLog(
  List<String> logs, {
  required Duration timeout,
}) async {
  final pattern = RegExp(r'丢弃|drop', caseSensitive: false);
  final unit = RegExp(r'分块|chunk', caseSensitive: false);
  bool hit() =>
      logs.any((line) => pattern.hasMatch(line) && unit.hasMatch(line));
  if (hit()) return true;
  final deadline = DateTime.now().add(timeout);
  while (!hit()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return true;
}

class _Upload {
  _Upload({required this.marker});

  final int marker;
  final Completer<String> gate = Completer<String>();
}

/// 注入式 HTTP 客户端：probe 一律 200；转写请求按测试策略放行。
class _ControlledHttpClient extends AsrHttpClient {
  final List<_Upload> uploads = <_Upload>[];

  /// 新上传自动放行的剩余数量（用完后挂起，等测试显式放行）。
  int autoReleaseBudget = 0;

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
    if (autoReleaseBudget > 0) {
      autoReleaseBudget--;
      upload.gate.complete(_textFor(upload.marker));
    }
    return upload.gate.future;
  }

  void release(_Upload upload, String text) {
    if (!upload.gate.isCompleted) upload.gate.complete(text);
  }
}

class _Harness {
  _Harness(this.service, this.tap, this.client, this.logs) {
    _eventsSub = service.events.listen(events.add);
  }

  static Future<_Harness> boot({
    required int maxBatchPendingChunks,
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
      maxBatchPendingChunks: maxBatchPendingChunks,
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
