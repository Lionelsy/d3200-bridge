import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:anker_recorder/audio/pcm_tap.dart';

/// PcmTap 慢客户端积压监控永久锁。
///
/// 现状：
///    - `write()` 对每个客户端直接 `socket.add`，dart:io Socket 没有公开的
///      发送缓冲水位 API；peer 完全不读时数据静默滞留（实测约 5.6 MB/min），
///      回收路径是 `done`（对端关闭）与水位轮询。
///    - 背压已实现（pcm_tap.dart）：1 Hz 独立 Timer 轮询
///      `socket.getRawOption(RawSocketOption(0xffff /*SOL_SOCKET*/, 0x1024
///      /*SO_NWRITE, macOS*/, Uint8List(4)))` 读发送缓冲已排队字节，
///      ≥128 KB（实测 send buffer 146988 的 87%）连续 10 采样走既有
///      `_dropClient` 淘汰，`getRawOption` 异常 fail-open 不淘汰。
///    - 默认 enforce；`PcmTap(slowClientLogOnly: true)` 保留为上线初期
///      观测模式（阈值未真机校准前可先只记录不淘汰）。
///    - 行为测试在 `pcm_tap_backpressure_test.dart`；本文件保留两条与
///      实现方式无关的永久锁，以及 log-only 观测模式下真 socket 的
///      行为回归。
///
/// 永久锁（永不 flush 与恰好一次回收，任何实现都必须满足）：
///    - `write()` 的每客户端发送调用是 `socket.add`，lib 源码里永远不出现
///      `.flush(`（in-flight flush 与下一次 add 互斥，抛 StateError 丢
///      客户端）。
///    - 客户端回收仍只有 `_dropClient` 一条恰好一次路径（淘汰、写错、
///      对端关闭共用），不得出现绕过它的第二条移除路径。
void main() {
  final source = File('lib/audio/pcm_tap.dart').readAsStringSync();

  group('永久锁：write 不用 flush，回收走 _dropClient 恰好一次路径', () {
    test('write() 的每客户端发送调用是 socket.add（永不 flush）', () {
      // socket.add() 是唯一的发送调用；add 与 in-flight flush 互斥，一旦
      // 有人在积压监控里引入 flush 排水探测，这里必须先失败。
      expect(source, contains('socket.add(pcm)'));
      // 禁的是调用形态 `.flush(`：lib 源码的注释本身写着 "Don't call
      // flush() per frame"（本文件记录过的现场结论），不能被裸 `flush(` 误伤。
      expect(source, isNot(contains('.flush(')),
          reason: '每帧/探测性 flush 会让下一次 add 抛 '
              '"StreamSink is bound to a stream" 并丢掉客户端');
    });

    test('accepted socket 必须消费读流，否则 EOF 永远不可见', () {
      // accept 后不 listen 的 socket 收不到读事件：对端空闲/半关断连（FIN）
      // 时本端永远停在 CLOSE_WAIT，clientCount 虚高、1 Hz watchdog 永不停表。
      expect(source, contains('socket.listen('),
          reason: 'accepted socket 必须 drain 读流，EOF 才能触发回收');
      // 读订阅之外仍要保留 socket.done 的错误消费者：对端 RST 会让写端
      // done 以 SocketException 完成，无人消费就是 zone 级未捕获异常。
      expect(source, contains('socket.done.then'),
          reason: 'socket.done 的异常消费者必须保留：RST 不得逃逸为未捕获异常');
    });

    test('背压已转正实现：水位/淘汰标记在场，淘汰与回收共用一条路径', () {
      // 判定标记必须在场（占位实现 = 回归）。
      expect(source, contains('getRawOption'));
      expect(source, contains('SO_NWRITE'));
      expect(source, contains('decodeSoNWrite'));
      expect(source, contains('shouldEvictSlowClient'));
      // 淘汰/写错/对端关闭仍共用 `_dropClient` 一条恰好一次移除路径；
      // 行为断言（淘汰后广播不中断、无第二条移除路径泄漏）见
      // pcm_tap_backpressure_test.dart。
      expect(source, contains('_dropClient(socket'));
    });
  });

  group('log-only 观测模式下的真 socket 行为（真 SO_NWRITE 轮询）', () {
    // 慢客户端 = 已连接但从不上报可读的 RawSocket（本机实测：内核
    // SO_SNDBUF 顶满后 Dart 侧继续无界缓冲，add() 不抛、done 不触发）。
    // 本测试用 log-only 观测模式（上线过渡配置）写远超单个 send buffer
    // 的数据，锁定的语义：
    //   - write() 不阻塞热路径（50 Hz 帧语义）；
    //   - 另一个正常客户端照常收到全部字节（慢客户端不影响他人）；
    //   - 观测模式永不淘汰（clientCount 保持 2 —— 只记录不动手）。
    // 默认 enforce 模式的淘汰行为在 pcm_tap_backpressure_test.dart 用
    // 注入水位的方式覆盖；这里的价值是真实 getRawOption 读数路径。
    test('慢客户端不读时：write 不阻塞、快客户端收全量、观测模式不淘汰',
        () async {
      final bound = await _startTap(logOnly: true);
      final tap = bound.tap;
      addTearDown(() => tap.dispose());

      final fast = await Socket.connect(
        InternetAddress.loopbackIPv4,
        bound.port,
      );
      final received = BytesBuilder(copy: false);
      fast.listen(received.add);
      final slow = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        bound.port,
      );
      // RawSocket 从不 listen（从不消费读事件），内核接收缓冲堆积后
      // TCP 窗口收缩 —— 本机验证过的"完全不读的 peer"模拟方式。
      // （listen(null) 反而会消费并丢弃事件，把窗口重新张开。）

      await _waitFor(() => tap.clientCount == 2, const Duration(seconds: 3));
      expect(tap.clientCount, 2, reason: '快/慢两个客户端都已连接');

      final frame = Uint8List(960); // 20 ms 帧（48 kHz PCM16 mono）
      const frames = 320; // 640 KB，远超单个内核 send buffer（约 146 KB）
      final sw = Stopwatch()..start();
      for (var i = 0; i < frames; i++) {
        tap.write(frame);
      }
      sw.stop();

      await _waitFor(
        () => received.length == frames * frame.length,
        const Duration(seconds: 5),
      );
      expect(
        received.length,
        frames * frame.length,
        reason: '快客户端必须收到全部字节（慢客户端不影响广播）',
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'write() 对不读的 peer 也不得阻塞热路径');
      expect(tap.clientCount, 2,
          reason: 'log-only 观测模式不淘汰：慢客户端仍在广播集合中');

      // 本用例锁定的仍是 done 回收：先由对端断开慢客户端（触发服务端
      // done 回收）。dispose() 对不读 peer 的关闭有宽限上界（超时后
      // destroy），这里不依赖也不断言那条路径。
      unawaited(slow.close());
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3));
      expect(tap.clientCount, 1, reason: '对端关闭后 done 路径回收慢客户端');
      fast.destroy();
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}

Future<int> _allocatePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

Future<_BoundTap> _startTap({bool logOnly = false}) async {
  Object? lastFailure;
  for (var attempt = 0; attempt < 5; attempt++) {
    final port = await _allocatePort();
    if (port == PcmTap.defaultPort) continue;
    final tap = PcmTap(port: port, slowClientLogOnly: logOnly);
    await tap.start();
    if (tap.enabled) return _BoundTap(tap, port);
    lastFailure = 'bind failed on allocated port $port';
    await tap.dispose();
  }
  fail('could not start PcmTap on an OS-allocated port: $lastFailure');
}

class _BoundTap {
  const _BoundTap(this.tap, this.port);

  final PcmTap tap;
  final int port;
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}
