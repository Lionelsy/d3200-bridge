// PcmTap 慢客户端淘汰（SO_NWRITE 水位 + 连击计数）。
//
// 生产参数是 1 Hz 轮询 / 128 KB 水位 / 连续 10 采样淘汰。测试不赌真实
// 时钟：`slowClientProbeInterval` 注入 5–10 ms 的假节拍（生产代码约定的
// 测试 seam），SO_NWRITE 读数经构造参数 `readPendingBytesOverride` 注入
// （它是 final 字段，可变脚本状态由闭包捕获的局部变量承担）。淘汰判定
// 同时有纯函数（`decodeSoNWrite` / `shouldEvictSlowClient`）与端到端两
// 条覆盖。所有等待都是条件轮询（`_waitFor`），没有固定 sleep。
//
// 「广播字节流不变」在本文件按逐字节比对锁定：淘汰发生前后写入的帧序
// 列，与正常客户端实际收到的流必须完全一致。

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('纯函数：decodeSoNWrite / shouldEvictSlowClient / 生产常量', () {
    test('decodeSoNWrite 按 host 端序读前 4 字节，短读数按 0 处理', () {
      final value = Uint8List(4);
      ByteData.sublistView(
        value,
      ).setUint32(0, PcmTap.slowClientHighWaterMarkBytes, Endian.host);
      expect(PcmTap.decodeSoNWrite(value), PcmTap.slowClientHighWaterMarkBytes);
      // 不足 4 字节的读数按 0 处理（0 在水位之下 → 不淘汰）。
      expect(PcmTap.decodeSoNWrite(Uint8List(3)), 0);
      expect(PcmTap.decodeSoNWrite(Uint8List(0)), 0);
    });

    test('生产阈值保持在记录在案的保守值（128 KB × 10 连击）', () {
      // 阈值改动必须是有意识的真机校准（依据见 pcm_tap_deferred_test.dart 文件头），
      // 这里锁定默认值，防悄悄调整。
      expect(PcmTap.slowClientHighWaterMarkBytes, 128 * 1024);
      expect(PcmTap.slowClientStrikeLimit, 10);
    });

    test('shouldEvictSlowClient：达到连击上限才淘汰；log-only 永不淘汰', () {
      final enforcing = PcmTap();
      expect(enforcing.shouldEvictSlowClient(0), isFalse);
      expect(
        enforcing.shouldEvictSlowClient(PcmTap.slowClientStrikeLimit - 1),
        isFalse,
        reason: '9 个连击还差一个采样，不许提前动手',
      );
      expect(enforcing.shouldEvictSlowClient(PcmTap.slowClientStrikeLimit), isTrue);
      expect(
        enforcing.shouldEvictSlowClient(PcmTap.slowClientStrikeLimit + 5),
        isTrue,
      );

      final logOnly = PcmTap(slowClientLogOnly: true);
      expect(
        logOnly.shouldEvictSlowClient(PcmTap.slowClientStrikeLimit * 10),
        isFalse,
        reason: 'log-only 是上线初期观测模式：只记录，永不淘汰',
      );
    });
  });

  group('端到端：水位轮询 → 淘汰 → 广播不中断', () {
    test(
      '持续高水位的客户端被淘汰：同一广播里正常客户端字节流逐字节不变，'
      '被淘汰的连接关闭',
      () async {
        final logs = <String>[];
        int? slowPort;
        var armed = false;
        final tap = await _startTap(
          (port) => PcmTap(
            port: port,
            slowClientProbeInterval: const Duration(milliseconds: 10),
            logSink: logs.add,
            readPendingBytesOverride: (socket) =>
                armed && socket.remotePort == slowPort
                ? PcmTap.slowClientHighWaterMarkBytes + 1234
                : 0,
          ),
        );
        addTearDown(tap.dispose);

        // 慢客户端先连（其本地端口用于在服务端识别它），快客户端后连。
        final slow = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
        slowPort = slow.port;
        final fast = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
        await _waitFor(() => tap.clientCount == 2, const Duration(seconds: 3));

        final received = BytesBuilder(copy: false);
        fast.listen(received.add);
        var slowClosed = false;
        slow.listen((_) {}, onDone: () => slowClosed = true);

        // 第一段广播：水位尚未武装，双方读数都是 0。
        final expected = BytesBuilder(copy: false);
        _broadcast(tap, expected, 0, 120);
        armed = true;

        // 第二段广播跨越淘汰点：慢客户端在第 10 个采样被移除，快客户端
        // 必须无感地继续收满全部字节。
        await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 5));
        _broadcast(tap, expected, 120, 80);

        await _waitFor(
          () => received.length == expected.length,
          const Duration(seconds: 5),
        );
        expect(
          received.takeBytes(),
          expected.takeBytes(),
          reason: '广播字节流必须不变：淘汰慢客户端前后，正常客户端收到的'
              '字节与写入序列逐字节一致（顺序 + 内容）',
        );

        expect(
          slowClosed,
          isTrue,
          reason: '淘汰必须真的断开连接（destroy），而不是留在广播集合里',
        );
        expect(
          logs.join('\n'),
          contains('evicting slow client'),
          reason: '淘汰必须留痕：Release 也要能从日志解释客户端为何消失',
        );
        expect(
          logs.join('\n'),
          contains('slow client backlog detected'),
          reason: '第一次命中水位的记录在场（观测/校准依据）',
        );

        fast.destroy();
        slow.destroy();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('淘汰后新客户端重连立即正常：后续广播全部到达、不被旧连击拖累', () async {
      int? stalePort;
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          slowClientProbeInterval: const Duration(milliseconds: 10),
          logSink: (_) {},
          // 只有陈旧客户端的端口注入高水位；重连的新客户端读数归零。
          readPendingBytesOverride: (socket) =>
              socket.remotePort == stalePort
              ? PcmTap.slowClientHighWaterMarkBytes
              : 0,
        ),
      );
      addTearDown(tap.dispose);

      final stale = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      stalePort = stale.port;
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      await _waitFor(() => tap.clientCount == 0, const Duration(seconds: 5));
      expect(tap.clientCount, 0, reason: '唯一的慢客户端被淘汰');

      // 淘汰后重连（helper 退避重生的恢复路径）：广播立即照常。
      final fresh = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      final received = BytesBuilder(copy: false);
      fresh.listen(received.add);
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      final expected = BytesBuilder(copy: false);
      _broadcast(tap, expected, 0, 40);
      await _waitFor(
        () => received.length == expected.length,
        const Duration(seconds: 5),
      );
      expect(received.takeBytes(), expected.takeBytes());
      // 重连客户端消费正常（读数 0）→ 连击保持 0：跨 4 个采样窗（10 ms）
      // 之后再检查一次，期间若有任何连击累积，淘汰早该发生。
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        tap.clientCount,
        1,
        reason: '读数归零的新客户端跨多个采样窗后仍不被淘汰',
      );

      fresh.destroy();
      stale.destroy();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('水位读数异常 fail-open：永不淘汰（非 macOS / 选项缺失也不丢客户端）', () async {
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          slowClientProbeInterval: const Duration(milliseconds: 5),
          logSink: (_) {},
          readPendingBytesOverride: (_) =>
              throw StateError('SO_NWRITE unavailable on this platform'),
        ),
      );
      addTearDown(tap.dispose);

      final client = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      _broadcast(tap, BytesBuilder(copy: false), 0, 40);
      // 远超 10 个采样窗的轮询之后，客户端必须还在。
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        tap.clientCount,
        1,
        reason: '读不到水位 = 没有证据，fail-open 绝不淘汰（80 ms ≫ 10×5 ms 采样窗）',
      );

      client.destroy();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('连击必须连续：水位回落清零并留「recovered」日志，10 个非连续高采样不淘汰', () async {
      final logs = <String>[];
      // 脚本化读数：高 4 采样 → 低 1 采样 → 高 6 采样（总计 10 个高采样，
      // 但没有连续 10 个）→ 之后停在低水位。任何时刻都不许淘汰。
      final script = <int>[
        ...List.filled(4, PcmTap.slowClientHighWaterMarkBytes),
        0,
        ...List.filled(6, PcmTap.slowClientHighWaterMarkBytes),
        0,
      ];
      var cursor = 0;
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          slowClientProbeInterval: const Duration(milliseconds: 5),
          logSink: logs.add,
          readPendingBytesOverride: (_) {
            final value = script[cursor.clamp(0, script.length - 1)];
            if (cursor < script.length) cursor++;
            return value;
          },
        ),
      );
      addTearDown(tap.dispose);

      final client = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      _broadcast(tap, BytesBuilder(copy: false), 0, 40);
      await _waitFor(
        () => cursor >= script.length,
        const Duration(seconds: 3),
      );
      await _waitFor(
        () => logs.any((line) => line.contains('slow client recovered')),
        const Duration(seconds: 3),
      );
      expect(
        tap.clientCount,
        1,
        reason: '4+6 个高采样中间被打断一次：连击清零，不得淘汰',
      );
      expect(
        logs.join('\n'),
        contains('slow client recovered'),
        reason: '回落到水位下必须清零并留痕',
      );

      client.destroy();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('log-only 观测模式：达到连击上限只记录「would evict」，客户端保留', () async {
      final logs = <String>[];
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          slowClientLogOnly: true,
          slowClientProbeInterval: const Duration(milliseconds: 5),
          logSink: logs.add,
          readPendingBytesOverride: (_) => PcmTap.slowClientHighWaterMarkBytes,
        ),
      );
      addTearDown(tap.dispose);

      final client = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      await _waitFor(
        () => logs.any((line) => line.contains('log-only: would evict slow client')),
        const Duration(seconds: 5),
      );
      expect(
        tap.clientCount,
        1,
        reason: '观测模式记录到本该淘汰的时刻，但客户端必须保留',
      );

      client.destroy();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('watchdog 生命周期：首个客户端启动轮询，最后一个客户端离开后停表', () async {
      var polls = 0;
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          slowClientProbeInterval: const Duration(milliseconds: 5),
          logSink: (_) {},
          readPendingBytesOverride: (_) {
            polls++;
            return 0;
          },
        ),
      );
      addTearDown(tap.dispose);

      final client = await Socket.connect(InternetAddress.loopbackIPv4, tap.port);
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));

      // 先证明轮询确实在跑（否则后面的停表断言是空的）。
      await _waitFor(() => polls > 3, const Duration(seconds: 3));

      // 对端强制关闭（helper 进程死亡 → 内核 RST/FIN 语义）。服务端现在
      // drain 读流、EOF 即可回收；这里继续用持续广播验证「对端销毁 → 回收」
      // 在生产里仍是发现死 helper 的路径，且回收仍走唯一一条 _dropClient。
      client.destroy();
      var cleanupSeq = 0;
      final dropped = await _waitFor(
        () {
          _broadcast(tap, BytesBuilder(copy: false), cleanupSeq++, 1);
          return tap.clientCount == 0;
        },
        const Duration(seconds: 3),
      );
      expect(dropped, isTrue, reason: '对端销毁后持续广播必须走 done 回收');

      // 客户端清空后：足够跑十几个采样窗的等待里，读数次数不得再增长。
      final pollsWhenIdle = polls;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        polls,
        pollsWhenIdle,
        reason: '无客户端时 watchdog 必须停表：空闲的 tap 不留轮询 Timer',
      );
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

/// 写 [count] 帧可区分的 20 ms 帧（48 kHz PCM16 mono）：帧序号在前 2 字节，
/// 其余 0xAB。同时把字节累积进 [expected]，供逐字节比对。
void _broadcast(PcmTap tap, BytesBuilder expected, int firstSeq, int count) {
  for (var seq = firstSeq; seq < firstSeq + count; seq++) {
    final frame = Uint8List(960);
    ByteData.sublistView(frame).setUint16(0, seq, Endian.little);
    for (var i = 2; i < frame.length; i++) {
      frame[i] = 0xab;
    }
    expected.add(frame);
    tap.write(frame);
  }
}

/// 在 OS 分配的空闲端口上启动 [factory] 构造的 tap（绝不碰生产端口 17890）。
Future<PcmTap> _startTap(PcmTap Function(int port) factory) async {
  Object? lastFailure;
  for (var attempt = 0; attempt < 5; attempt++) {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    if (port == PcmTap.defaultPort) continue;
    final tap = factory(port);
    await tap.start();
    if (tap.enabled) return tap;
    lastFailure = 'bind failed on allocated port $port';
    await tap.dispose();
  }
  fail('could not start PcmTap on an OS-allocated port: $lastFailure');
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}
