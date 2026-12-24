// ASR 纯客户端（lib/platform/asr_service.dart + asr_transport.dart）的协议级测试。
//
// 全部走「假 transport」：
//   * FakeAsrServer：真实 loopback HTTP + WS + multipart 的假 ASR 服务；
//   * FakePcmTap：真实 loopback TCP 的假 PcmTap（测试自己推送 PCM）；
//   * RecordingHttpClient：注入式超时/不可达/鉴权失败。
//
// 覆盖 ask 的 ①②③④：
//   ① stream / batch / auto 三模式（含 auto 的 /health→/v1/models 回退、握手失败
//      本 take 内降级 batch、session_lost 后下一 take 自动改 batch）；
//   ② 401、超时、断线重连、服务不可达 → 健康状态 + error 事件；每次失败都验证
//      「录音路径不受影响」（startTake/stopTake 不抛、不产生录音侧副作用）；
//   ③ 尾块：非整秒 PCM 的最后一帧必须到达服务端（stream）或按 16 kHz WAV 上传
//      （batch），且 final 文本包含结尾；
//   ④ token 隔离：每个 take 独立 WS 会话，旧 token 的消息被丢弃，新 take 的
//      partial/final 不含旧文本。
//
// 另含探测深度：failed 后 probe 恢复 stopped/ready、stream 的 WS
// 握手失败 fail-closed、auto 降级 batch 不冒充流式、batch 不声称 POST
// 已验证、录音中跳过 WS 探测并标注未验证。
//
// 时序纪律：不 sleep 赌时序。等待分三类——
//   * 事件流（service.events）与 ValueListenable 上的条件等待（waitUntil）；
//   * 服务端观测到的字节数 / multipart 上传（真实传输完成后再 stop）；
//   * batch 的「尾字节已读入会话」用 FIN + 自动重连作为确定性屏障
//     （FakePcmTap.drainAndWaitForReconnect：TCP 保证字节先于 FIN 送达）。
// 超时/重连的时长由被测代码的注入参数（finalTimeout / chunkSeconds）控制。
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 的 binding 会把所有 HttpClient 替换成「永远 400」的 mock。
  // 本套需要真实 loopback（假服务），因此显式退回真实实现。
  HttpOverrides.global = null;

  group('stream（WebSocket /v1/stream）', () {
    test('原样转发 48k PCM、partial 累积，stop 后 final 含尾块字节数', () async {
      final h = await Harness.boot(finalTimeout: const Duration(seconds: 3));
      addTearDown(h.dispose);

      h.server.finalTextBuilder = (session) => '共${session.bytesAtStop}字节';

      h.service.startTake(101, fileId: 7);
      await waitUntil(() => h.server.streams.isNotEmpty, reason: 'WS 会话建立');
      final session = h.server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));

      expect(session.startToken, 101);
      expect(session.startFileId, 7);
      expect(session.uri.path, '/v1/stream', reason: '流式端点固定 /v1/stream');
      expect(
        session.uri.queryParameters['sample_rate'],
        '48000',
        reason: '音频契约固定 48 kHz，桥接不重采样',
      );
      expect(
        session.authorization,
        isNull,
        reason: '未配置 key 时不发 Authorization（服务端可匿名）',
      );

      // 0.4 s 的非整秒尾块：38400 字节，必须原样（48 kHz PCM16）到达服务端。
      final tail = pcm16(400);
      await h.tap.write(tail);
      await waitUntil(
        () => session.receivedBytes == tail.length,
        reason: 'stream 原样转发 ${tail.length} 字节',
      );

      session.sendPartial('今天');
      session.sendPartial('今天天气不错');
      await waitUntil(() => h.partials.length == 2, reason: '两条 partial');
      expect(h.partials.map((event) => event.text), [
        '今天',
        '今天天气不错',
      ], reason: 'partial 是累积文本：服务端每帧给全量，客户端不再拼接重复段');
      expect(h.partials.every((event) => event.takeToken == 101), isTrue);

      final finalEvent = h.nextFinal();
      h.service.stopTake(101);
      final result = await finalEvent;

      expect(result.takeToken, 101);
      expect(result.fileId, 7);
      expect(
        result.text,
        '共${tail.length}字节',
        reason: 'final 由服务端在 stop 后给出，且其依据是 stop 前收到的全部音频',
      );
      expect(
        session.bytesAtStop,
        tail.length,
        reason: '最后一块音频在 {type:stop} 之前全部到达（尾块不丢）',
      );
      expect(session.log.first, 'start:101');
      expect(session.log.last, 'stop:101');
      expect(h.finals, hasLength(1), reason: '一次 take 只发布一次 final');
    });

    test('starting 期间 startTake 排队，ready 后只用该 token 开一次会话', () async {
      final gate = Completer<void>();
      final client = RecordingHttpClient(
        onGet: (uri, bearer) async {
          await gate.future; // 卡住 probe，让 health 停在 starting
          return _jsonOk(const {'status': 'ok'});
        },
      );
      final h = await Harness.boot(
        httpClient: client,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      await h.service.loadSettings();
      h.service.start();
      await waitUntil(
        () => h.service.health.value == AsrServiceHealth.starting,
        reason: 'health=starting',
      );

      h.service.startTake(305, fileId: 11);
      expect(h.server.streams, isEmpty, reason: 'starting 期间不建会话，只排队');

      gate.complete();
      await h.waitHealth(AsrServiceHealth.ready);
      await waitUntil(
        () => h.server.streams.isNotEmpty,
        reason: '排队 take 在 ready 后启动',
      );
      expect(h.server.streams, hasLength(1));
      final session = h.server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));
      expect(session.startToken, 305);
      expect(session.startFileId, 11, reason: '排队时记录的 fileId 在启动时补发');

      final finalEvent = h.nextFinal();
      h.service.stopTake(305);
      await finalEvent;
    });

    test('负数 device take token 在 starting 期间排队，ready 后正常开会话', () async {
      final gate = Completer<void>();
      final client = RecordingHttpClient(
        onGet: (uri, bearer) async {
          await gate.future; // 卡住 probe，让 health 停在 starting
          return _jsonOk(const {'status': 'ok'});
        },
      );
      final h = await Harness.boot(
        httpClient: client,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      await h.service.loadSettings();
      h.service.start();
      await waitUntil(
        () => h.service.health.value == AsrServiceHealth.starting,
        reason: 'health=starting',
      );

      h.service.startTake(0, fileId: 99);
      h.service.startTake(-1, fileId: 23);
      expect(h.server.streams, isEmpty, reason: 'starting 期间不建会话，只排队');

      gate.complete();
      await h.waitHealth(AsrServiceHealth.ready);
      await waitUntil(
        () => h.server.streams.isNotEmpty,
        reason: '负数 token 的排队 take 在 ready 后启动',
      );
      expect(h.server.streams, hasLength(1), reason: 'token 0 被拒绝，不建会话');
      final session = h.server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));
      expect(session.startToken, -1);
      expect(session.startFileId, 23, reason: '排队时记录的 fileId 在启动时补发');

      h.service.bindFile(-1, 41);
      final finalEvent = h.nextFinal();
      h.service.stopTake(-1);
      final result = await finalEvent;
      expect(result.takeToken, -1);
      expect(result.fileId, 41, reason: '负 token 的 bindFile 同样生效');
    });

    test('final 超时：用最近 partial 兜底，只发一次 final，录音路径无异常', () async {
      final h = await Harness.boot(
        finalTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(h.dispose);
      h.server.sendFinalOnStop = false; // 服务端不回 final

      h.service.startTake(102);
      await waitUntil(() => h.server.streams.isNotEmpty);
      final session = h.server.streams.single;
      await session.started.future.timeout(const Duration(seconds: 3));

      session.sendPartial('最后草稿');
      await waitUntil(() => h.partials.isNotEmpty, reason: 'partial 上屏');

      final finalEvent = h.nextFinal();
      h.service.stopTake(102);
      final result = await finalEvent;

      expect(result.text, '最后草稿', reason: '超时兜底用最近 partial');
      expect(result.takeToken, 102);
      expect(h.finals, hasLength(1), reason: '兜底 final 只发一次');
      expect(
        h.logs.any((line) => line.contains('final 超时')),
        isTrue,
        reason: '超时必须留日志（Release 下 debugPrint 是空操作）',
      );
      expect(
        h.service.health.value,
        AsrServiceHealth.ready,
        reason: 'stop 阶段的 final 超时不改变会话健康（录音已结束）',
      );
    });

    test('WS 握手 401：auth_failed error + health=failed，且不发 final', () async {
      final h = await Harness.boot();
      addTearDown(h.dispose);
      h.server.wsRejectStatus = 401;
      h.server.maxStreamSessions = 0;

      final errorEvent = h.nextError();
      h.service.startTake(103);

      final error = await errorEvent;
      expect(error.takeToken, 103);
      expect(error.code, 'auth_failed', reason: '401 归为鉴权失败，不重试');
      expect(h.server.streamAttempts, 1, reason: '鉴权失败只握手一次；不得走断线重连');
      await h.waitHealth(AsrServiceHealth.failed);
      expect(h.finals, isEmpty, reason: '鉴权失败的 take 不发布 final');

      // 录音路径不受影响：take 已结束，stop 是幂等 no-op，不抛异常。
      h.service.stopTake(103);
      await Future<void>.delayed(Duration.zero);
      expect(h.finals, isEmpty);
    });

    test('断线重连：同一 take 重连一次、保留已上屏前缀，final 拼接两段文本', () async {
      final h = await Harness.boot();
      addTearDown(h.dispose);
      h.server.finalTextBuilder = (session) => '后半段';

      h.service.startTake(201);
      await waitUntil(() => h.server.streams.isNotEmpty);
      final first = h.server.streams.single;
      await first.started.future.timeout(const Duration(seconds: 3));

      first.sendPartial('前半段');
      await waitUntil(() => h.partials.isNotEmpty, reason: '第一段 partial');

      // 服务端「掉线」：正常关闭帧 → 客户端必须重连同一 take。
      await first.close();
      await waitUntil(
        () => h.server.streams.length == 2,
        timeout: const Duration(seconds: 5),
        reason: '重连后的第二个 WS 会话',
      );
      final second = h.server.streams[1];
      await second.started.future.timeout(const Duration(seconds: 3));
      expect(second.startToken, 201, reason: '重连仍是同一 take token（不是新 take）');
      expect(
        h.details.contains('ASR 连接中断，正在重连（1/3）…'),
        isTrue,
        reason: 'recovering 对外表示为 starting + detail，不是 failed',
      );
      expect(h.healthValues, contains(AsrServiceHealth.starting));

      final finalEvent = h.nextFinal();
      h.service.stopTake(201);
      final result = await finalEvent;

      expect(result.text, '前半段后半段', reason: '重连后 final 必须包含断开前已确认的文本前缀');
      expect(h.errors, isEmpty, reason: '一次成功重连不算 session_lost');
      expect(h.finals, hasLength(1));
    });

    test(
      '重连 3 次耗尽：session_lost、health=failed、不发 final；auto 下一 take 自动改走 batch',
      () async {
        final h = await Harness.boot(mode: AsrMode.auto);
        addTearDown(h.dispose);
        h.server.maxStreamSessions = 1; // 只接受首个 WS
        h.server.wsRejectStatus = 503; // 之后全部拒绝（非鉴权 → 可重试）
        h.server.transcriptionText = (upload) => '降级后的批量文本';

        h.service.startTake(401);
        await waitUntil(() => h.server.streams.isNotEmpty);
        final first = h.server.streams.single;
        await first.started.future.timeout(const Duration(seconds: 3));

        final errorEvent = h.nextError(timeout: const Duration(seconds: 10));
        await first.close(); // 掉线 → 250/500/1000 ms 三次重连全部 503
        final error = await errorEvent;

        expect(error.code, 'session_lost');
        expect(error.takeToken, 401);
        await h.waitHealth(AsrServiceHealth.failed);
        expect(h.finals, isEmpty, reason: '丢会话的 take 不发布 final');
        expect(h.server.streams, hasLength(1), reason: '3 次重连都被拒绝，不应建立新会话');

        // auto：下一 take 在 take 边界自动复活 batch，无需用户重新开关。
        final acceptedBefore = h.tap.acceptedCount;
        h.service.startTake(402, fileId: 8);
        await waitUntil(
          () => h.tap.acceptedCount > acceptedBefore,
          reason: '新 take 的 PcmTap 连接',
        );
        expect(
          h.service.health.value,
          AsrServiceHealth.ready,
          reason: '新 take 边界把 batch 复活为 ready',
        );

        final tail = pcm16(400);
        await h.tap.write(tail);
        await h.tap.drainAndWaitForReconnect();

        final finalEvent = h.nextFinal();
        h.service.stopTake(402);
        final result = await finalEvent;

        expect(result.takeToken, 402);
        expect(result.text, '降级后的批量文本');
        expect(h.server.batches, hasLength(1));
        expect(
          h.server.streams,
          hasLength(1),
          reason: '复活后的 take 直接走 batch，不再尝试 WS',
        );
      },
    );

    test('token 隔离：新 take 用新会话/新 token，旧 token 的消息被丢弃', () async {
      final h = await Harness.boot();
      addTearDown(h.dispose);

      // take A
      h.service.startTake(501, fileId: 21);
      await waitUntil(() => h.server.streams.isNotEmpty);
      final sessionA = h.server.streams.single;
      await sessionA.started.future.timeout(const Duration(seconds: 3));
      h.server.finalTextBuilder = (session) => '甲 take 的转写';
      sessionA.sendPartial('甲');
      await waitUntil(() => h.partials.isNotEmpty, reason: 'take A partial');

      final finalA = h.nextFinal();
      h.service.stopTake(501);
      final resultA = await finalA;
      expect(resultA.takeToken, 501);
      expect(resultA.text, '甲 take 的转写');

      // take B：服务端在 start 后注入一条旧 token 的 partial。
      h.server.staleTokenOnStart = 501;
      h.server.staleTokenText = '甲 take 的旧草稿';
      h.server.partialsOnStart.add('乙');
      h.server.finalTextBuilder = (session) => '乙 take 的转写';

      h.service.startTake(502, fileId: 22);
      await waitUntil(() => h.server.streams.length == 2, reason: 'take B 新会话');
      final sessionB = h.server.streams[1];
      await sessionB.started.future.timeout(const Duration(seconds: 3));
      expect(sessionB.startToken, 502, reason: '每个 take 独立 WS 会话与 token');

      await waitUntil(
        () => h.partials.any((event) => event.takeToken == 502),
        reason: 'take B 的有效 partial',
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        h.partials.where((event) => event.takeToken == 502).map((e) => e.text),
        ['乙'],
        reason: '旧 token 的 partial 被静默丢弃，新 take 的草稿不串旧文本',
      );

      final finalB = h.nextFinal();
      h.service.stopTake(502);
      final resultB = await finalB;

      expect(resultB.takeToken, 502);
      expect(resultB.fileId, 22);
      expect(
        resultB.text,
        '乙 take 的转写',
        reason: 'final 只属于新 take，不含甲 take 的任何文本',
      );
      expect(h.finals.map((event) => event.takeToken), [
        501,
        502,
      ], reason: 'final 的 token 归属严格正确');
    });
  });

  group('batch（multipart /v1/audio/transcriptions）', () {
    test('不建 WS；尾块按 16k/mono/PCM16 WAV 上传，final 含尾块文本', () async {
      final h = await Harness.boot(
        mode: AsrMode.batch,
        chunkSeconds: 1,
        finalTimeout: const Duration(seconds: 5),
      );
      addTearDown(h.dispose);
      h.server.transcriptionText = (upload) => upload.index == 0 ? '前半段' : '尾块';

      h.service.startTake(601, fileId: 31);
      await h.tap.waitForClients(1);

      // 第一块：0.5 s → 8000 个 16 kHz 样本（48k/3）。
      await h.tap.write(pcm16(500));
      await h.tap.drainAndWaitForReconnect();
      await waitUntil(
        () => h.server.batches.length == 1,
        timeout: const Duration(seconds: 5),
        reason: '分块定时器上传第一块',
      );

      // 尾块：0.4 s（非整秒）→ 6400 个样本，必须在 stop 时冲刷并等待完成。
      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();

      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 6));
      h.service.stopTake(601);
      final result = await finalEvent;

      expect(h.server.sawStreamRequest, isFalse, reason: 'batch 模式绝不发起 WS 连接');
      expect(h.server.batches, hasLength(2), reason: '第一块 + 尾块');

      final firstWav = h.server.batches[0].wav;
      final tailWav = h.server.batches[1].wav;
      expect(firstWav, isNotNull, reason: 'multipart 的 file 段必须是可解析 WAV');
      expect(tailWav, isNotNull);
      for (final wav in [firstWav!, tailWav!]) {
        expect(wav.riff, 'RIFF');
        expect(wav.wave, 'WAVE');
        expect(wav.sampleRate, 16000, reason: '批量路径必须 48k→16k');
        expect(wav.channels, 1);
        expect(wav.bitsPerSample, 16);
        expect(wav.blockAlign, 2);
        expect(wav.byteRate, 32000);
        expect(
          wav.dataLength,
          wav.payloadLength,
          reason: 'data 长度必须精确等于载荷长度（不补齐、不截断）',
        );
      }
      expect(firstWav.sampleCount, 8000, reason: '0.5 s × 16 kHz');
      expect(tailWav.sampleCount, 6400, reason: '0.4 s 非整秒尾块完整上传（不丢最后一块、不补静音）');

      final upload = h.server.batches[1];
      expect(upload.fields['response_format'], 'json');
      expect(
        upload.contentType,
        'multipart/form-data',
        reason: 'multipart 上传（boundary 由解析成功的 WAV 间接证明）',
      );
      expect(upload.fields['file'], isNull, reason: 'file 段是二进制，不是文本字段');
      expect(
        upload.contentLength,
        greaterThan(44),
        reason: '显式 Content-Length（服务端不需要 chunked）',
      );

      final finalText = result.text ?? '';
      expect(finalText, '前半段尾块', reason: 'final = 各分块文本按序累积，且包含尾块识别结果');
      expect(finalText.endsWith('尾块'), isTrue, reason: 'final 含结尾');
      expect(result.takeToken, 601);
    });

    test('分块 401：终止本 take（auth_failed），不发 final', () async {
      final h = await Harness.boot(mode: AsrMode.batch, chunkSeconds: 1);
      addTearDown(h.dispose);
      h.server.transcriptionStatus = 401;

      h.service.startTake(602);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(300));
      await h.tap.drainAndWaitForReconnect();

      final errorEvent = h.nextError();
      final error = await errorEvent;

      expect(error.code, 'auth_failed');
      expect(error.takeToken, 602);
      await h.waitHealth(AsrServiceHealth.failed);
      expect(h.finals, isEmpty, reason: '鉴权失败不发布 final');
      expect(h.server.batches, hasLength(1), reason: '鉴权失败不可重试');

      h.service.stopTake(602);
      await Future<void>.delayed(Duration.zero);
      expect(h.finals, isEmpty);
    });

    test('尾块 500：重试后只发一条 batch_failed，不阻塞 stop 与 final（用已累积文本兜底）', () async {
      final h = await Harness.boot(
        mode: AsrMode.batch,
        chunkSeconds: 1,
        finalTimeout: const Duration(seconds: 5),
      );
      addTearDown(h.dispose);
      h.server.transcriptionText = (upload) => '前半段';
      h.server.transcriptionStatusFor = (upload) =>
          upload.index == 0 ? 200 : 500;

      h.service.startTake(603);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(500));
      await h.tap.drainAndWaitForReconnect();
      await waitUntil(
        () => h.server.batches.length == 1,
        timeout: const Duration(seconds: 5),
        reason: '第一块成功',
      );

      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();

      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 6));
      h.service.stopTake(603);
      final result = await finalEvent;

      expect(
        h.errors.where((event) => event.code == 'batch_failed'),
        hasLength(1),
        reason: '一个失败块重试耗尽后只发一条 batch_failed',
      );
      expect(result.text, '前半段', reason: '尾块失败不吞掉已识别的文本，也不阻塞 stop/final');
      // 首块 1 次 + 尾块 5xx 重试 3 次；失败分块也不会把异常抛到录音路径。
      expect(h.server.batches, hasLength(4));
    });
  });

  group('auto', () {
    test('/health 404 但 /v1/models 200 → 直接走 batch，不尝试 WS', () async {
      final h = await Harness.boot(mode: AsrMode.auto);
      addTearDown(h.dispose);
      h.server.healthStatus = 404;
      h.server.transcriptionText = (upload) => '批量回退文本';

      final availability = await h.service.probe();
      expect(availability.available, isTrue, reason: '/v1/models 200 视为可达');
      expect(h.server.getPaths, contains('/health'));
      expect(h.server.getPaths, contains('/v1/models'));

      h.service.start();
      await h.waitHealth(AsrServiceHealth.ready);

      h.service.startTake(701);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();

      final finalEvent = h.nextFinal();
      h.service.stopTake(701);
      final result = await finalEvent;

      expect(h.server.sawStreamRequest, isFalse, reason: '不健康时不试 WS');
      expect(h.server.batches, hasLength(1));
      expect(h.server.batches.single.wav!.sampleCount, 6400);
      expect(result.text, '批量回退文本');
    });

    test('WS 握手失败 → 本 take 内降级 batch 并回放握手期间缓冲的音频', () async {
      final h = await Harness.boot(mode: AsrMode.auto);
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0; // 拒绝一切 WS
      h.server.wsRejectStatus = 503; // 非鉴权：auto 允许降级
      h.server.transcriptionText = (upload) => '降级后的批量文本';

      final availability = await h.service.probe();
      expect(availability.available, isTrue);
      h.service.start();
      await h.waitHealth(AsrServiceHealth.ready);

      h.service.startTake(702);
      await waitUntil(
        () => h.details.any((detail) => detail?.contains('降级') ?? false),
        reason: 'auto 记录降级 detail',
      );
      await h.tap.waitForClients(1);

      final tail = pcm16(250); // 12000 样本 → 4000 @16k
      await h.tap.write(tail);
      await h.tap.drainAndWaitForReconnect();

      final finalEvent = h.nextFinal();
      h.service.stopTake(702);
      final result = await finalEvent;

      expect(h.server.streams, isEmpty, reason: '没有成功的 WS 会话');
      expect(h.server.sawStreamRequest, isTrue, reason: '确实尝试过握手');
      expect(h.server.batches, hasLength(1), reason: '降级后走 batch');
      expect(
        h.server.batches.single.wav!.sampleCount,
        4000,
        reason: '握手期间缓冲的音频必须回放进首个 batch 窗口（不丢开头）',
      );
      expect(result.text, '降级后的批量文本');
      expect(
        h.service.health.value,
        AsrServiceHealth.ready,
        reason: '降级后仍是可用状态（detail 说明已降级）',
      );
    });
  });

  // 探测深度与“重新检查”。真实 probeAsrWebSocket 只在显式注入时使能
  // （Harness 默认 no-op，保持既有 stream 会话计数断言不受影响）。
  group('探测与重新检查', () {
    test('failed 后 probe（未启用）：health 回到 stopped，detail 从失败原因更新为可用', () async {
      final h = await Harness.boot(
        mode: AsrMode.batch,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      h.server.healthStatus = 500;
      h.server.modelsStatus = 500;
      final first = await h.service.probe();
      expect(first.available, isFalse);
      expect(h.service.health.value, AsrServiceHealth.failed);
      final failedDetail = h.service.healthDetail.value ?? '';
      expect(failedDetail, contains('/health: HTTP 500'));
      expect(failedDetail, contains('/v1/models: HTTP 500'));
      await waitUntil(() => h.errors.isNotEmpty, reason: 'probe_failed 事件');
      expect(h.errors.single.code, 'probe_failed');

      h.server.healthStatus = 200;
      h.server.modelsStatus = 200;
      final second = await h.service.probe();

      expect(second.available, isTrue);
      expect(
        h.service.health.value,
        AsrServiceHealth.stopped,
        reason: '开关从未打开（_started=false）：检查成功只能回到 stopped',
      );
      expect(h.service.healthDetail.value, contains('ASR 服务可用（批量）'));
      expect(h.service.healthDetail.value, isNot(failedDetail));
      expect(
        h.details,
        contains('正在检查 ASR 服务…'),
        reason: '重新检查过程必须对外可见（starting + detail）',
      );
      expect(h.server.streams, isEmpty, reason: 'batch 探测不建 WS');
      expect(h.server.transcriptionRequests, 0, reason: 'probe 不上传音频');

      // 检查成功 ≠ 启动：未开启的 take 仍被忽略，不连 PcmTap。
      h.service.startTake(9001);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(h.tap.clientCount, 0);
    });

    test('failed 后 probe（已启用）：health 回到 ready，无需用户重开开关', () async {
      final h = await Harness.boot(mode: AsrMode.batch);
      addTearDown(h.dispose);
      expect(h.service.health.value, AsrServiceHealth.ready);

      h.server.healthStatus = 500;
      h.server.modelsStatus = 500;
      final failed = await h.service.probe();
      expect(failed.available, isFalse);
      await h.waitHealth(AsrServiceHealth.failed);

      h.server.healthStatus = 200;
      h.server.modelsStatus = 200;
      final recovered = await h.service.probe();

      expect(recovered.available, isTrue);
      expect(
        h.service.health.value,
        AsrServiceHealth.ready,
        reason: '_started=true：检查成功恢复 ready',
      );
      expect(h.service.healthDetail.value, contains('ASR 服务可用（批量）'));
      expect(h.server.transcriptionRequests, 0);
    });

    test('stream 模式 WS 未升级（503）：probe=failed，detail 含状态码与可执行建议', () async {
      final h = await Harness.boot(
        mode: AsrMode.stream,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0;
      h.server.wsRejectStatus = 503;

      final availability = await h.service.probe();

      expect(availability.available, isFalse);
      expect(h.service.health.value, AsrServiceHealth.failed);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('WebSocket 握手失败'));
      expect(detail, contains('HTTP 503'));
      expect(detail, contains('改用批量模式'), reason: '失败原因必须给出下一步动作');
      expect(detail, isNot(contains('降级')), reason: 'stream 模式失败不得静默降级');
      expect(detail, isNot(contains('ASR 服务可用')));
      expect(h.server.sawStreamRequest, isTrue);
      expect(h.server.streamAttempts, 1, reason: '只握手一次，不自动重试');
      expect(h.server.streams, isEmpty);
      expect(
        h.server.transcriptionRequests,
        0,
        reason: 'stream 模式失败不得偷偷改走批量',
      );
      await waitUntil(() => h.errors.isNotEmpty, reason: 'probe_failed 事件');
      expect(h.errors.single.code, 'probe_failed');
    });

    test('stream 模式 WS 鉴权失败（401）：failed 不降级，原因指向 Key/批量', () async {
      final h = await Harness.boot(
        mode: AsrMode.stream,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0;
      h.server.wsRejectStatus = 401;

      final availability = await h.service.probe();

      expect(availability.available, isFalse);
      expect(h.service.health.value, AsrServiceHealth.failed);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('鉴权失败'));
      expect(detail, contains('HTTP 401'));
      expect(detail, contains('API Key'));
      expect(detail, contains('批量模式'));
      expect(h.server.streamAttempts, 1);
      expect(h.server.transcriptionRequests, 0, reason: '鉴权失败不得静默降级');
    });

    test('auto：WS 503 但 HTTP 200 → 降级 batch 且不声称流式，start 不再多开 WS', () async {
      final h = await Harness.boot(
        mode: AsrMode.auto,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0;
      h.server.wsRejectStatus = 503;

      final availability = await h.service.probe();

      expect(
        availability.available,
        isTrue,
        reason: 'HTTP 可达 + 非鉴权 WS 失败 → auto 允许降级',
      );
      expect(h.service.health.value, AsrServiceHealth.stopped);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('ASR 服务可用（批量）'));
      expect(
        detail,
        isNot(contains('ASR 服务可用（流式）')),
        reason: 'WS 没通就不能声称流式可用',
      );
      expect(detail, contains('已降级为批量'));
      expect(
        detail,
        contains('尚未验证'),
        reason: '降级后必须标注批量上传转写尚未验证',
      );
      expect(h.server.streamAttempts, 1);
      expect(h.server.streams, isEmpty);
      expect(h.server.transcriptionRequests, 0, reason: '探测阶段不上传音频');

      h.service.start();
      await h.waitHealth(AsrServiceHealth.ready);
      expect(
        h.server.streamAttempts,
        1,
        reason: 'start 复用 probe 的传输结论，不再开第二条 WS',
      );
      expect(h.service.healthDetail.value, contains('ASR 服务已就绪（批量）'));
      expect(
        h.service.healthDetail.value,
        isNot(contains('ASR 服务已就绪（流式）')),
      );
    });

    test('auto 降级后的 take 直接走 batch：不再尝试 WS，final 来自批量转写', () async {
      final h = await Harness.boot(
        mode: AsrMode.auto,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0;
      h.server.wsRejectStatus = 503;
      h.server.transcriptionText = (upload) => '降级后的批量文本';

      final availability = await h.service.probe();
      expect(availability.available, isTrue);
      h.service.start();
      await h.waitHealth(AsrServiceHealth.ready);

      h.service.startTake(801, fileId: 31);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();

      final finalEvent = h.nextFinal();
      h.service.stopTake(801);
      final result = await finalEvent;

      expect(h.server.streamAttempts, 1, reason: '降级后的 take 不再尝试 WS');
      expect(h.server.batches, hasLength(1));
      expect(h.server.batches.single.wav!.sampleCount, 6400);
      expect(result.text, '降级后的批量文本');
    });

    test('auto 降级后显式 probe 会重新尝试 WS：服务修复后 detail 回到流式', () async {
      final h = await Harness.boot(
        mode: AsrMode.auto,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);
      h.server.maxStreamSessions = 0;
      h.server.wsRejectStatus = 503;
      await h.service.probe();
      expect(h.service.healthDetail.value, contains('已降级为批量'));

      h.server.maxStreamSessions = 1000; // 服务恢复 WS 能力
      final recovered = await h.service.probe();

      expect(recovered.available, isTrue);
      expect(
        h.server.streamAttempts,
        2,
        reason: '显式 probe 不能被上一次 auto 降级粘滞',
      );
      expect(h.service.healthDetail.value, contains('ASR 服务可用（流式）'));
      expect(h.service.healthDetail.value, isNot(contains('已降级')));
      await waitUntil(
        () => h.server.streams.single.closed,
        reason: '探测会话必须在 101 后立即关闭',
      );
      expect(h.server.transcriptionRequests, 0);
    });

    test('batch 模式：probe/start 明说“未验证上传转写”，探测阶段零 POST', () async {
      final h = await Harness.boot(
        mode: AsrMode.batch,
        probe: false,
        start: false,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);

      final availability = await h.service.probe();
      expect(availability.available, isTrue);
      final probeDetail = h.service.healthDetail.value ?? '';
      expect(probeDetail, contains('ASR 服务可用（批量）'));
      expect(
        probeDetail,
        contains('批量模式仅验证连通/鉴权，未验证上传转写'),
        reason: 'batch probe 不得声称 POST 已可用',
      );
      expect(probeDetail, isNot(contains('已验证上传')));
      expect(
        h.server.sawStreamRequest,
        isFalse,
        reason: 'batch 模式即使注入真实 WS probe 也不握手',
      );
      expect(h.server.transcriptionRequests, 0, reason: 'probe 不上传音频');

      h.service.start();
      await h.waitHealth(AsrServiceHealth.ready);
      final startDetail = h.service.healthDetail.value ?? '';
      expect(startDetail, contains('ASR 服务已就绪（批量）'));
      expect(startDetail, contains('未验证上传转写'));
      expect(h.server.transcriptionRequests, 0, reason: 'start 也不上传音频');

      // 批量链路本身可用；但“已验证”只能由真实 POST 触发，探测阶段不得暗示。
      h.server.transcriptionText = (upload) => '批量转写';
      h.service.startTake(901, fileId: 41);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();
      final finalEvent = h.nextFinal();
      h.service.stopTake(901);
      final result = await finalEvent;
      expect(h.server.batches, hasLength(1));
      expect(result.text, '批量转写');
    });

    test('录音进行中 probe 跳过 WS 探测并明确标注未验证，不冒充已检验', () async {
      final h = await Harness.boot(
        mode: AsrMode.stream,
        streamProbe: probeAsrWebSocket,
      );
      addTearDown(h.dispose);

      h.service.startTake(902, fileId: 51);
      await waitUntil(() => h.server.streams.length >= 2, reason: 'take 的 WS 会话');
      final takeSession = h.server.streams.last;
      await takeSession.started.future.timeout(const Duration(seconds: 3));
      final attemptsBefore = h.server.streamAttempts;

      final availability = await h.service.probe();

      expect(availability.available, isTrue);
      expect(
        h.server.streamAttempts,
        attemptsBefore,
        reason: '录音中不得再开第二条 WS 与 take 抢并发',
      );
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('录音进行中，跳过 WebSocket 探测'));
      expect(detail, contains('流式传输未验证'));
      expect(h.service.health.value, AsrServiceHealth.ready);
    });
  });

  group('健康状态与 fail-closed', () {
    test(
      '未配置：probe=unavailable、health=unavailable、零网络请求，enabled 强制 false',
      () async {
        final h = await Harness.boot(
          settings: const AsrSettings(enabled: true),
          probe: false,
          start: false,
        );
        addTearDown(h.dispose);

        final availability = await h.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, '未配置 ASR 服务地址');
        expect(h.service.health.value, AsrServiceHealth.unavailable);
        expect(
          h.server.requests,
          isEmpty,
          reason: '未配置时绝不发起任何网络活动（fail-closed）',
        );

        // 无 URL 时 enabled 不能被持久化为 true。
        final applied = await h.service.applySettings(
          const AsrSettings(enabled: true),
        );
        expect(applied.ok, isTrue);
        expect(applied.settings.enabled, isFalse);
        expect(h.savedSettings.last.enabled, isFalse);

        // 未 start 的 take 直接忽略，不建会话、不联网。
        h.service.startTake(1);
        await Future<void>.delayed(Duration.zero);
        expect(h.server.requests, isEmpty);
        expect(h.events, isEmpty);
      },
    );

    test('非法 URL：applySettings 拒绝且保留旧配置；/health 403 直接判鉴权', () async {
      final server = await FakeAsrServer.start();
      final h = await Harness.boot(
        server: server,
        settings: AsrSettings(
          enabled: false,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
        ),
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      await h.service.loadSettings();
      expect(h.service.settings.baseUrl, server.baseUrl);

      for (final bad in [
        'http://user:pass@127.0.0.1:8390',
        'http://127.0.0.1:8390/?key=abc',
        'ftp://127.0.0.1:8390',
        'not a url',
      ]) {
        final applied = await h.service.applySettings(
          AsrSettings(enabled: true, baseUrl: bad),
        );
        expect(applied.ok, isFalse, reason: '拒绝 $bad');
        expect(applied.message, contains('服务地址无效'));
        expect(
          h.service.settings.baseUrl,
          server.baseUrl,
          reason: '拒绝时保留旧配置（不写入半成品）',
        );
      }

      h.server.healthStatus = 403;
      final availability = await h.service.probe();
      expect(availability.available, isFalse);
      expect(availability.reason, contains('鉴权失败（HTTP 403）'));
      expect(h.service.health.value, AsrServiceHealth.unavailable);
      expect(
        h.server.getPaths.where((path) => path == '/v1/models'),
        isEmpty,
        reason: '/health 已明确鉴权失败时不再多余探测 /v1/models',
      );
    });

    test(
      '/health 200 但 /v1/models 401 → 配置错误 unavailable（不再等到首个 take 才失败）',
      () async {
        final h = await Harness.boot(probe: false, start: false);
        addTearDown(h.dispose);
        h.server.modelsStatus = 401;

        final availability = await h.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, contains('鉴权失败（HTTP 401）'));
        expect(h.service.health.value, AsrServiceHealth.unavailable);
        expect(h.server.getPaths, contains('/health'));

        h.service.start();
        await h.waitHealth(AsrServiceHealth.unavailable);
        expect(h.server.streams, isEmpty, reason: '鉴权不通过不建会话');
      },
    );

    test('服务不可达 / 超时：health=failed + detail 含两条探测路径，录音路径零副作用', () async {
      for (final failure in [
        (
          kind: AsrTransportFailure.network,
          message: '无法连接 ASR 服务：Connection refused',
        ),
        (kind: AsrTransportFailure.timeout, message: 'ASR 服务连接超时'),
      ]) {
        final client = RecordingHttpClient(
          onGet: (uri, bearer) =>
              throw AsrTransportException(failure.kind, failure.message),
        );
        final h = await Harness.boot(
          httpClient: client,
          probe: false,
          start: false,
        );
        final availability = await h.service.probe();

        expect(availability.available, isFalse);
        expect(
          h.service.health.value,
          AsrServiceHealth.failed,
          reason: '${failure.kind} 是运行时失败而非配置错误',
        );
        expect(
          h.service.healthDetail.value,
          allOf(
            contains('/health: ${failure.message}'),
            contains('/v1/models: ${failure.message}'),
          ),
          reason: 'detail 必须能让人定位是哪两条探测路径失败',
        );

        // 录音路径完全不受影响：这些调用不抛异常、不产生 partial/final；
        // 但探测失败本身必须有一条可观察的 error 事件。
        h.service.startTake(703);
        h.service.stopTake(703);
        await Future<void>.delayed(Duration.zero);
        expect(h.partials, isEmpty);
        expect(h.finals, isEmpty, reason: '失败不伪造 partial/final');
        expect(
          h.errors,
          hasLength(1),
          reason: 'probe 失败必须发 error 事件（不能只改 health）',
        );
        expect(h.errors.single.code, 'probe_failed');
        expect(h.server.streams, isEmpty);

        await h.dispose();
      }
    });
    test(
      '自签 HTTPS：TLS 握手失败被归为 health=failed + error 事件，绝不停在 starting',
      () async {
        // 真实的 TLS 握手失败（HandshakeException 是 IOException 子类），不是
        // 用 fake 客户端伪造的异常。
        final certDir = await Directory.systemTemp.createTemp('asr_tls_');
        addTearDown(() async {
          try {
            await certDir.delete(recursive: true);
          } catch (_) {}
        });
        final cert = '${certDir.path}/cert.pem';
        final key = '${certDir.path}/key.pem';
        final generated = await Process.run('openssl', [
          'req',
          '-x509',
          '-newkey',
          'rsa:2048',
          '-keyout',
          key,
          '-out',
          cert,
          '-days',
          '2',
          '-nodes',
          '-subj',
          '/CN=localhost',
        ]);
        expect(
          generated.exitCode,
          0,
          reason: 'openssl 生成自签证书失败：${generated.stderr}',
        );
        final context = SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key);
        final server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          context,
        );
        addTearDown(() => server.close(force: true));
        server.listen((request) {
          request.response.statusCode = 200;
          request.response.write('{}');
          request.response.close();
        });

        final h = await Harness.boot(
          settings: AsrSettings(
            enabled: true,
            baseUrl: 'https://127.0.0.1:${server.port}',
            mode: AsrMode.batch,
          ),
          probe: false,
          start: false,
        );
        addTearDown(h.dispose);

        final availability = await h.service.probe();
        expect(availability.available, isFalse);
        expect(
          h.service.health.value,
          AsrServiceHealth.failed,
          reason: '不可信证书是运行时失败；不得停在 starting，也不得抛到 UI',
        );
        expect(h.service.health.value, isNot(AsrServiceHealth.starting));
        expect(h.service.healthDetail.value, contains('/health'));
        await waitUntil(
          () => h.errors.isNotEmpty,
          reason: '兜底必须发 error 事件，不能只改 health',
        );
        expect(h.errors.last.code, 'probe_failed');
      },
    );
  });

  group('openLocalTranscription（一次性本地文件上传）', () {
    test('不读设置、不改 health、不发请求', () async {
      final logs = <String>[];
      var settingLoads = 0;
      final http = RecordingHttpClient();
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async {
          settingLoads++;
          return const AsrSettings(baseUrl: 'http://127.0.0.1:9');
        },
        secretStore: MemoryAsrSecretStore(),
        httpClient: http,
        logSink: logs.add,
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      expect(settingLoads, 1);
      expect(service.health.value, AsrServiceHealth.stopped);
      expect(service.healthDetail.value, '未启用在线转写');
      final healthBefore = service.health.value;
      final detailBefore = service.healthDetail.value;

      final events = <AsrEvent>[];
      final subscription = service.events.listen(events.add);
      addTearDown(subscription.cancel);

      final open = await service.openLocalTranscription();

      expect(open.isReady, isTrue);
      expect(open.unavailableReason, isNull);
      expect(
        open.client!.endpoint.transcriptionsUri.toString(),
        'http://127.0.0.1:9/v1/audio/transcriptions',
      );
      expect(service.health.value, healthBefore, reason: '本地转写不改 health');
      expect(service.healthDetail.value, detailBefore);
      expect(settingLoads, 1, reason: 'openLocalTranscription 不得再读设置');
      expect(http.gets, isEmpty);
      expect(http.uploads, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty, reason: '不得发任何 AsrEvent');
    });

    test('未配置与非法地址给出与设置页一致的文案', () async {
      final empty = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(),
        secretStore: MemoryAsrSecretStore(),
        httpClient: RecordingHttpClient(),
        logSink: (_) {},
      );
      addTearDown(empty.dispose);
      await empty.loadSettings();
      final unconfigured = await empty.openLocalTranscription();
      expect(unconfigured.isReady, isFalse);
      expect(unconfigured.unavailableReason, '未配置 ASR 服务地址');

      final invalid = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async =>
            const AsrSettings(baseUrl: 'ftp://127.0.0.1:9'),
        secretStore: MemoryAsrSecretStore(),
        httpClient: RecordingHttpClient(),
        logSink: (_) {},
      );
      addTearDown(invalid.dispose);
      await invalid.loadSettings();
      final badUrl = await invalid.openLocalTranscription();
      expect(badUrl.isReady, isFalse);
      expect(
        badUrl.unavailableReason,
        'ASR 服务地址无效（仅支持 http/https/ws/wss）',
      );
    });

    test('Key 不可用时返回 unavailable 而不是抛异常', () async {
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(
          baseUrl: 'http://127.0.0.1:9',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
        ),
        secretStore: RecordingSecretStore(initial: null),
        httpClient: RecordingHttpClient(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final open = await service.openLocalTranscription();

      expect(open.isReady, isFalse);
      expect(open.unavailableReason, contains('API Key 不可用'));
    });
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

AsrHttpResult _jsonOk(Object body) => AsrHttpResult(
  statusCode: 200,
  body: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

/// 一个被测服务 + 假服务端 + 假 PcmTap + 事件/健康记录。
class Harness {
  Harness._(this.service, this.server, this.tap, this.logs) {
    _eventsSub = service.events.listen(events.add);
    service.health.addListener(_recordHealth);
    service.healthDetail.addListener(_recordDetail);
    _recordHealth();
    _recordDetail();
  }

  static Future<Harness> boot({
    AsrMode mode = AsrMode.stream,
    AsrSettings? settings,
    FakeAsrServer? server,
    AsrHttpClient? httpClient,
    AsrSecretStore? secretStore,
    int chunkSeconds = 60,
    Duration finalTimeout = const Duration(seconds: 2),
    Duration tailDrain = Duration.zero,
    Duration connectTimeout = const Duration(seconds: 2),
    AsrStreamProbe? streamProbe,
    Duration wsProbeTimeout = const Duration(seconds: 5),
    bool probe = true,
    bool start = true,
  }) async {
    final fakeServer = server ?? await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    final logs = <String>[];
    final saved = <AsrSettings>[];
    final effective =
        settings ??
        AsrSettings(
          enabled: true,
          baseUrl: fakeServer.baseUrl,
          mode: mode,
          chunkSeconds: chunkSeconds,
          timeoutMs: 3000,
        );
    final service = AsrService.forTesting(
      settingsLoader: () async => effective,
      settingsSaver: (value) async => saved.add(value),
      secretStore: secretStore ?? MemoryAsrSecretStore(),
      httpClient: httpClient,
      pcmPort: tap.port,
      tailDrain: tailDrain,
      finalTimeout: finalTimeout,
      connectTimeout: connectTimeout,
      streamProbe: streamProbe,
      wsProbeTimeout: wsProbeTimeout,
      logSink: logs.add,
    );
    final harness = Harness._(service, fakeServer, tap, logs);
    harness.savedSettings = saved;
    if (probe) {
      final availability = await service.probe();
      if (start && availability.available) {
        service.start();
        await harness.waitHealth(AsrServiceHealth.ready);
      }
    }
    return harness;
  }

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final List<String> logs;
  late List<AsrSettings> savedSettings;

  final List<AsrEvent> events = <AsrEvent>[];
  final List<AsrServiceHealth> healthValues = <AsrServiceHealth>[];
  final List<String?> details = <String?>[];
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

  Future<void> waitHealth(AsrServiceHealth value) => waitUntil(
    () => service.health.value == value,
    reason:
        'health=$value（当前 ${service.health.value} / ${service.healthDetail.value}）',
  );

  void _recordHealth() => healthValues.add(service.health.value);

  void _recordDetail() => details.add(service.healthDetail.value);

  Future<void> dispose() async {
    service.health.removeListener(_recordHealth);
    service.healthDetail.removeListener(_recordDetail);
    await _eventsSub.cancel();
    await service.dispose();
    await tap.close();
    await server.close();
  }
}
