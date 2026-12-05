// B11: Wi-Fi export failures must reach the join sheet / banner / menu bar as
// one reason + one action. The raw WebSocket/SocketException text stays in the
// service log; these tests pin the pure mapper and the SoftAP timeout path that
// can produce a user-visible failure before any socket exists.

import 'dart:async';

import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A custom exception whose [toString] is exactly what the mapper sees.
class _RawError implements Exception {
  _RawError(this.message);

  final String message;

  @override
  String toString() => message;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('reason + action for high-frequency Wi-Fi failures', () {
    test('a typed failure shows its own message', () {
      final failure = WifiExportFailure(
        softApTimeoutMessage,
        TimeoutException('no 1A05 reply'),
      );

      expect(wifiExportErrorText(failure), softApTimeoutMessage);
      expect(wifiExportErrorText(failure), contains('重新开始导出'));
      expect(
        wifiExportErrorText(failure),
        isNot(contains('no 1A05 reply')),
        reason: 'the cause is for the log, never the join sheet',
      );
      expect(
        failure.toString(),
        contains('no 1A05 reply'),
        reason: 'the original cause is kept for the log only',
      );
    });

    test('a timeout asks to confirm the hotspot then retry', () {
      final text = wifiExportErrorText(TimeoutException('join timed out'));

      expect(text, '导出超时。请确认设备热点仍可连接后重新导出。');
      expect(text, contains('导出超时'));
      expect(text, contains('重新导出'));
      expect(text, isNot(contains('TimeoutException')));
    });

    test('a failed WebSocket connect names the hotspot action', () {
      final text = wifiExportErrorText(
        Exception('WebSocket connect failed: Connection refused'),
      );

      expect(text, '无法连接设备热点，导出没有开始。请确认已加入设备热点后重新导出。');
      expect(text, contains('设备热点'));
      expect(text, contains('重新导出'));
      expect(text, isNot(contains('WebSocket connect failed')));
    });

    test('a cancellation is a neutral status, not an error report', () {
      expect(wifiExportErrorText(StateError('已取消 Wi‑Fi 导出')), '已取消导出');
      expect(wifiExportErrorText(Exception('cancelled')), '已取消导出');
    });

    test('a rejected Wi-Fi config keeps the reason but drops the flag', () {
      final text = wifiExportErrorText(StateError('设备拒绝 Wi‑Fi 配置（flag=3）'));

      expect(text, '设备拒绝了 Wi-Fi 配置，请重新开始导出。');
      expect(text, contains('设备拒绝'));
      expect(text, isNot(contains('flag=')));
      expect(text, isNot(contains('Bad state')));
    });

    test('a Chinese reason without an action gains the retry action', () {
      final text = wifiExportErrorText(StateError('网络中断'));

      expect(text, '网络中断。请保持设备靠近电脑后重新导出。');
      expect(text, contains('网络中断'));
      expect(text, contains('重新导出'));
      expect(text, isNot(contains('Bad state')));
    });

    test('a Chinese reason that already has an action is unchanged', () {
      const message = '设备热点未开启，请先重新导出';
      expect(wifiExportErrorText(StateError(message)), message);
    });

    test('unknown/empty/ASCII failures fall back to one safe sentence', () {
      for (final error in <Object?>[
        null,
        '',
        _RawError('unknown'),
        _RawError('websocket closed'),
      ]) {
        expect(
          wifiExportErrorText(error),
          wifiExportGenericText,
          reason: 'input: $error',
        );
      }
    });
  });

  group('raw exception text never enters the user copy', () {
    final technical = <_RawError>[
      _RawError('PlatformException(code: 500)'),
      _RawError('Error Domain=NSURLErrorDomain Code=-1004'),
      _RawError('SocketException: Connection refused (errno 61)'),
      _RawError('WebSocketException: Connection reset'),
      _RawError('#0      _connect (package:foo/bar.dart:12:3)'),
      _RawError('Instance of StateError'),
    ];

    for (final error in technical) {
      test('rejects ${error.message}', () {
        final text = wifiExportErrorText(error);

        expect(
          text,
          isNot(contains(error.message)),
          reason: 'the raw exception must stay in the log',
        );
        for (final marker in <String>[
          'PlatformException',
          'Error Domain=',
          'Code=',
          'errno',
          '.dart:',
          '#0',
          'Instance of',
        ]) {
          expect(text, isNot(contains(marker)), reason: marker);
        }
      });
    }
  });

  test(
    'the SoftAP timeout emits and throws the same actionable copy',
    () async {
      final service = WifiExportService(
        blePackets: const Stream.empty(),
        bleWrite: (_) async {},
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      await expectLater(
        service.openSoftAp(timeout: const Duration(milliseconds: 20)),
        throwsA(
          isA<WifiExportFailure>()
              .having(
                (failure) => failure.message,
                'message',
                softApTimeoutMessage,
              )
              .having(
                (failure) => failure.cause,
                'cause',
                isA<TimeoutException>(),
              ),
        ),
      );

      await pumpEventQueue();
      final error = events.lastWhere(
        (event) => event.phase == ExportPhase.error,
      );
      expect(error.error, softApTimeoutMessage);
      expect(error.message, '设备热点超时');
      expect(error.error, isNot(contains('TimeoutException')));
    },
  );
}
