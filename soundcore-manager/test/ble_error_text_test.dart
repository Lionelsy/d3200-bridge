// B11: BLE failures must reach the user as one reason + one action.
//
// These tests pin the pure mapper; the controller/device/menu-bar tests use
// the same function, so a regression here would leak a PlatformException code
// or stack frame into a banner or the menu bar's `error` row.

import 'dart:async';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A custom exception whose [toString] is exactly what the mapper sees.
class _RawError implements Exception {
  _RawError(this.message);

  final String message;

  @override
  String toString() => message;
}

void main() {
  group('reason + action for high-frequency BLE failures', () {
    test('a timeout says the device did not answer and asks to reconnect', () {
      final text = bleErrorText(TimeoutException('write timed out'));

      expect(text, bleTimeoutErrorText);
      expect(text, contains('设备无响应'));
      expect(text, contains('重新连接'));
      expect(text, isNot(contains('TimeoutException')));
      expect(text, isNot(contains('write timed out')));
    });

    test('a PlatformException becomes the generic reconnect sentence', () {
      final text = bleErrorText(
        PlatformException(
          code: 'gatt-133',
          message: 'write failed',
          details: 'Error Domain=CBATTErrorDomain Code=3',
        ),
      );

      expect(text, bleGenericErrorText);
      expect(text, contains('设备通信中断'));
      expect(text, contains('重新连接'));
      expect(text, isNot(contains('gatt-133')));
      expect(text, isNot(contains('CBATTErrorDomain')));
      expect(text, isNot(contains('Code=')));
    });

    test('a Chinese domain message keeps its reason and gains an action', () {
      final text = bleErrorText(StateError('设备拒绝连接'));

      expect(text, '设备拒绝连接。请重试或重新连接设备。');
      expect(text, contains('设备拒绝连接'));
      expect(text, contains(bleRetryAction));
      expect(text, isNot(contains('Bad state')));
    });

    test('a Chinese message that already has an action is unchanged', () {
      const message = '连接进行中，请稍候';
      expect(bleErrorText(StateError(message)), message);
    });

    test('a Bad state prefix is stripped before the reason is shown', () {
      final text = bleErrorText(_RawError('Bad state: 写入失败'));

      expect(text, '写入失败。请重试或重新连接设备。');
      expect(text, isNot(contains('Bad state')));
    });

    test(
      'an unmapped ASCII/empty error falls back to the generic sentence',
      () {
        for (final error in <Object?>[
          null,
          '',
          _RawError('start write failed'),
          _RawError('unknown error'),
        ]) {
          expect(
            bleErrorText(error),
            bleGenericErrorText,
            reason: 'input: $error',
          );
        }
      },
    );
  });

  group('raw exception text never enters the user copy', () {
    final technical = <_RawError>[
      _RawError('Error Domain=CBATTErrorDomain Code=3'),
      _RawError('设备连接失败 (errno 61)'),
      _RawError('SocketException: Connection refused'),
      _RawError('#0      _connect (package:foo/bar.dart:12:3)'),
      _RawError('Instance of PlatformException'),
    ];

    for (final error in technical) {
      test('rejects ${error.message}', () {
        final text = bleErrorText(error);

        expect(text, bleGenericErrorText);
        expect(text, isNot(contains(error.message)));
        for (final marker in <String>[
          'PlatformException',
          'Error Domain=',
          'Code=',
          'errno',
          '.dart:',
          '#0',
          'Instance of',
          'Bad state',
        ]) {
          expect(text, isNot(contains(marker)), reason: marker);
        }
      });
    }
  });
}
