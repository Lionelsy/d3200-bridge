// PcmTap 启动/监听错误的日志可见性。
//
// Release 构建下 `debugPrint` 是空操作：端口 17890 被占用（bind 失败）或
// loopback listener 的 accept 出错时，若只 debugPrint，线上日志里完全看不到
// 原因。PcmTap 必须先经过可注入的日志通道（logSink，测试用它捕获），默认
// 接到平台日志 `logAppError`，落到与桥接共享的
// `Library/Logs/soundcore-bridge.log`。慢客户端的观测日志已经走这条通道，
// 启动/监听错误必须同样可见。
//
// 覆盖：
//   1. 端口被占用时 bind 失败经日志通道（注入 logSink 或默认 logAppError）
//      可见（含端口），不抛异常；
//   2. 源码契约：bind failed / accept error 都经过日志通道，默认连到
//      logAppError，不再只 debugPrint（accept 是平台级事件，单测无法确定
//      构造，用源码契约锁定，避免这条 Release 可见性再次退化）；
//   3. 既有保护不回归：FLUTTER_TEST 下默认端口 17890 仍不绑定、port 0
//      仍能交给系统分配端口。

import 'dart:io';
import 'dart:math';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bind 失败通过日志通道可见（注入 sink 或平台日志），不抛异常', () async {
    // 捕获全局 debugPrint：平台日志（logAppError）在 debug 下也走这里，
    // 因此本用例同时接受「注入 logSink」和「默认 logAppError」两种接线。
    final printed = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) printed.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    // 先占住一个 OS 分配的端口，再让 PcmTap 绑同一个端口：确定性的 bind 失败。
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(blocker.close);
    final sinkLines = <String>[];
    final tap = PcmTap(port: blocker.port, logSink: sinkLines.add);
    addTearDown(tap.dispose);

    await tap.start();

    expect(tap.enabled, isFalse, reason: '端口被占用时启动失败，但不得抛异常拖垮音频路径');
    expect(tap.clientCount, 0);

    final viaSink = sinkLines
        .where((line) => line.contains('bind failed'))
        .join('\n');
    final viaAppLog = printed
        .where((line) => line.contains('[App]') && line.contains('bind failed'))
        .join('\n');
    expect(
      viaSink.isNotEmpty || viaAppLog.isNotEmpty,
      isTrue,
      reason:
          '启动失败必须走日志通道（注入 logSink 或默认 logAppError）：'
          'Release 下裸 debugPrint 在线上不可见',
    );
    final visible = viaSink.isNotEmpty ? viaSink : viaAppLog;
    expect(visible, contains('${blocker.port}'), reason: '日志必须能定位到具体端口');
  });

  test('bind failed / accept error 默认走持久化应用日志，不再只 debugPrint', () {
    final source = File('lib/audio/pcm_tap.dart').readAsStringSync();

    expect(
      source,
      contains('app_log.dart'),
      reason: 'PcmTap 必须复用平台日志（logAppError）作为默认错误落盘通道',
    );
    expect(
      source,
      contains('logAppError'),
      reason: '默认错误日志必须连到 logAppError，Release 下才写得到日志文件',
    );

    for (final marker in const ['bind failed', 'accept error']) {
      final index = source.indexOf(marker);
      expect(index, greaterThanOrEqualTo(0), reason: '错误标记必须在场：$marker');
      // 标记前后各取一段窗口：实现可能写成 _log('… bind failed …')，
      // 也可能写成 logAppError('…', error)；两者都算通过，debugPrint 不算。
      final window = source.substring(
        max(0, index - 160),
        min(source.length, index + 240),
      );
      expect(
        window,
        anyOf(contains('_log'), contains('logAppError')),
        reason:
            '$marker 必须写入日志通道（注入 sink / logAppError），'
            '不能只调用 debugPrint',
      );
    }
  });

  test('FLUTTER_TEST 下默认端口仍不绑定，port 0 仍可交系统分配', () async {
    expect(Platform.environment['FLUTTER_TEST'], 'true');

    final defaultPort = PcmTap(logSink: (_) {});
    addTearDown(defaultPort.dispose);
    await defaultPort.start();
    expect(defaultPort.enabled, isFalse, reason: '单测绝不允许碰生产端口 17890（既有保护）');
    // 第二次 start 仍是 no-op。
    await defaultPort.start();
    expect(defaultPort.enabled, isFalse);

    final ephemeral = PcmTap(port: 0, logSink: (_) {});
    addTearDown(ephemeral.dispose);
    await ephemeral.start();
    expect(ephemeral.enabled, isTrue, reason: 'port 0 由系统分配空闲端口，测试能力保留');
    await ephemeral.dispose();
    expect(ephemeral.enabled, isFalse);
  });
}
