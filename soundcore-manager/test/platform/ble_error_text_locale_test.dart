// BLE failure copy across locales: typed errors render in the active language,
// untyped English-mode input fails closed, and the Chinese compatibility path
// keeps its old rules. Raw exception text never reaches the user copy.

import 'dart:async';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

class _RawError implements Exception {
  _RawError(this.message);

  final String message;

  @override
  String toString() => message;
}

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

bool _hasCjk(String text) => _cjk.hasMatch(text);

String _stripped(Object? error) =>
    (error?.toString() ?? '').replaceFirst(
      RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
      '',
    ).trim();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('exported getters follow the active locale without changing zh bytes', () {
    expect(bleGenericErrorText, '设备通信中断，请重新连接');
    expect(bleTimeoutErrorText, '设备无响应，请重新连接');
    expect(bleRetryAction, '请重试或重新连接设备。');
    expect(bleGenericErrorText, zh.bleErrorGeneric);
    expect(bleTimeoutErrorText, zh.errorDeviceNoResponse);
    expect(bleRetryAction, zh.bleErrorRetryAction);

    AppL10n.apply(const Locale('en'));
    expect(bleGenericErrorText, en.bleErrorGeneric);
    expect(bleTimeoutErrorText, en.errorDeviceNoResponse);
    expect(bleRetryAction, en.bleErrorRetryAction);
    expect(bleGenericErrorText, isNot(zh.bleErrorGeneric));
    expect(bleTimeoutErrorText, isNot(zh.errorDeviceNoResponse));
    expect(bleRetryAction, isNot(zh.bleErrorRetryAction));
    expect(_hasCjk(bleGenericErrorText), isFalse);
    expect(_hasCjk(bleTimeoutErrorText), isFalse);
    expect(_hasCjk(bleRetryAction), isFalse);

    AppL10n.apply(const Locale('zh'));
    expect(bleGenericErrorText, zh.bleErrorGeneric);
  });

  test('TimeoutException maps to the localized device-no-response copy', () {
    final zhText = bleErrorText(TimeoutException('write timed out'));
    expect(zhText, zh.errorDeviceNoResponse);
    expect(zhText, bleTimeoutErrorText);
    expect(zhText, isNot(contains('TimeoutException')));
    expect(zhText, isNot(contains('write timed out')));

    AppL10n.apply(const Locale('en'));
    final enText = bleErrorText(TimeoutException('write timed out'));
    expect(enText, en.errorDeviceNoResponse);
    expect(enText, bleTimeoutErrorText);
    expect(_hasCjk(enText), isFalse);
    expect(enText, isNot(contains('TimeoutException')));
    expect(enText, isNot(contains('write timed out')));
  });

  test('PlatformException falls back to the localized generic sentence', () {
    final error = PlatformException(
      code: 'gatt-133',
      message: 'write failed',
      details: 'Error Domain=CBATTErrorDomain Code=3',
    );
    final zhText = bleErrorText(error);
    expect(zhText, zh.bleErrorGeneric);
    expect(zhText, bleGenericErrorText);
    expect(zhText, isNot(contains('gatt-133')));
    expect(zhText, isNot(contains('CBATTErrorDomain')));
    expect(zhText, isNot(contains('Code=')));

    AppL10n.apply(const Locale('en'));
    final enText = bleErrorText(error);
    expect(enText, en.bleErrorGeneric);
    expect(enText, bleGenericErrorText);
    expect(_hasCjk(enText), isFalse);
    expect(enText, isNot(contains('gatt-133')));
    expect(enText, isNot(contains('CBATTErrorDomain')));
    expect(enText, isNot(contains('Code=')));
  });

  test('UserFacingException renders its catalog message in both locales', () {
    final withAction = UserFacingException(M.deviceNoResponse);
    expect(bleErrorText(withAction), zh.errorDeviceNoResponse);
    expect(bleErrorText(withAction), isNot(contains(zh.bleErrorRetryAction)));

    final withoutAction = UserFacingException(M.recordingInUse);
    expect(
      bleErrorText(withoutAction),
      '${zh.errorRecordingInUse}。${zh.bleErrorRetryAction}',
    );

    AppL10n.apply(const Locale('en'));
    expect(bleErrorText(withAction), en.errorDeviceNoResponse);
    expect(bleErrorText(withAction), isNot(contains(en.bleErrorRetryAction)));
    final enWithoutAction = bleErrorText(withoutAction);
    expect(
      enWithoutAction,
      '${en.errorRecordingInUse}. ${en.bleErrorRetryAction}',
    );
    expect(_hasCjk(enWithoutAction), isFalse);
    expect(bleErrorText(withAction), isNot(enWithoutAction));
  });

  test('English mode fails closed for untyped error strings', () {
    AppL10n.apply(const Locale('en'));
    final inputs = <Object?>[
      StateError('设备拒绝连接'),
      Exception('连接进行中，请稍候'),
      _RawError('设备拒绝连接'),
      _RawError('start write failed'),
      null,
      '',
    ];
    for (final error in inputs) {
      final text = bleErrorText(error);
      expect(text, en.bleErrorGeneric, reason: 'input: $error');
      expect(_hasCjk(text), isFalse, reason: 'input: $error');
      final raw = _stripped(error);
      if (raw.isNotEmpty) {
        expect(text, isNot(contains(raw)), reason: 'input: $error');
      }
    }
  });

  test('Chinese compatibility path keeps pass-through and appended actions', () {
    expect(
      bleErrorText(StateError('设备拒绝连接')),
      '设备拒绝连接。请重试或重新连接设备。',
    );
    expect(
      bleErrorText(Exception('连接进行中，请稍候')),
      '连接进行中，请稍候',
    );
    final stripped = bleErrorText(_RawError('Bad state: 写入失败'));
    expect(stripped, '写入失败。请重试或重新连接设备。');
    expect(stripped, isNot(contains('Bad state')));
    expect(
      bleErrorText(_RawError('start write failed')),
      zh.bleErrorGeneric,
    );
    expect(bleErrorText(StateError('请稍后重试')), '请稍后重试');
  });

  test('BleError keeps typed localized messages and appends only when needed', () {
    final zhTimedOut = BleError(
      BleFailureKind.connectTimeout,
      zh.bleErrorConnectTimeout,
    );
    expect(zhTimedOut.includesAction, isTrue);
    expect(bleErrorText(zhTimedOut), zh.bleErrorConnectTimeout);

    final zhNotConnected = BleError(
      BleFailureKind.notConnected,
      zh.menuStateDisconnected,
    );
    expect(zhNotConnected.includesAction, isFalse);
    expect(
      bleErrorText(zhNotConnected),
      '${zh.menuStateDisconnected}。${zh.bleErrorRetryAction}',
    );

    final technical = BleError(BleFailureKind.connectTimeout, 'Error Domain=x');
    expect(bleErrorText(technical), zh.bleErrorGeneric);

    AppL10n.apply(const Locale('en'));
    final enTimedOut = BleError(
      BleFailureKind.connectTimeout,
      en.bleErrorConnectTimeout,
    );
    expect(bleErrorText(enTimedOut), en.bleErrorConnectTimeout);
    expect(_hasCjk(bleErrorText(enTimedOut)), isFalse);

    final enNotConnected = BleError(
      BleFailureKind.notConnected,
      en.menuStateDisconnected,
    );
    final enText = bleErrorText(enNotConnected);
    expect(enText, '${en.menuStateDisconnected}. ${en.bleErrorRetryAction}');
    expect(_hasCjk(enText), isFalse);

    final enTechnical = BleError(
      BleFailureKind.connectTimeout,
      'Error Domain=x',
    );
    expect(bleErrorText(enTechnical), en.bleErrorGeneric);
    expect(_hasCjk(bleErrorText(enTechnical)), isFalse);
  });
}
