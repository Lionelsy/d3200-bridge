// Wi-Fi export failure copy across locales: typed failures, cancellation and
// timeouts render in the active language, untyped English-mode input fails
// closed, and the Chinese compatibility path keeps its old rules.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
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
    expect(softApTimeoutMessage, '设备热点没有就绪，请重新开始导出。');
    expect(
      wifiLinkLostMessage,
      '与设备的连接已断开，导出没有完成。请确认设备热点仍可连接后重新导出。',
    );
    expect(wifiExportGenericText, '导出失败。请保持设备靠近电脑后重新导出。');
    expect(softApTimeoutMessage, zh.wifiErrorSoftApTimeout);
    expect(wifiLinkLostMessage, zh.wifiErrorLinkLost);
    expect(wifiExportGenericText, zh.wifiErrorGeneric);

    AppL10n.apply(const Locale('en'));
    expect(softApTimeoutMessage, en.wifiErrorSoftApTimeout);
    expect(wifiLinkLostMessage, en.wifiErrorLinkLost);
    expect(wifiExportGenericText, en.wifiErrorGeneric);
    expect(softApTimeoutMessage, isNot(zh.wifiErrorSoftApTimeout));
    expect(wifiLinkLostMessage, isNot(zh.wifiErrorLinkLost));
    expect(wifiExportGenericText, isNot(zh.wifiErrorGeneric));
    expect(_hasCjk(softApTimeoutMessage), isFalse);
    expect(_hasCjk(wifiLinkLostMessage), isFalse);
    expect(_hasCjk(wifiExportGenericText), isFalse);

    AppL10n.apply(const Locale('zh'));
    expect(wifiExportGenericText, zh.wifiErrorGeneric);
  });

  test('typed WifiExportFailure keeps its localized message and cause', () {
    final error = WifiExportFailure(
      softApTimeoutMessage,
      TimeoutException('no 1A05 reply'),
    );
    expect(wifiExportErrorText(error), zh.wifiErrorSoftApTimeout);
    expect(error.toString(), contains('no 1A05 reply'));

    AppL10n.apply(const Locale('en'));
    final enFailure = WifiExportFailure(
      softApTimeoutMessage,
      TimeoutException('no 1A05 reply'),
    );
    final enText = wifiExportErrorText(enFailure);
    expect(enText, en.wifiErrorSoftApTimeout);
    expect(_hasCjk(enText), isFalse);
    expect(enText, isNot(contains('no 1A05 reply')));
    expect(enFailure.toString(), contains('no 1A05 reply'));
  });

  test('typed WifiExportStateError classifies without locale sniffing', () {
    final cancelled = WifiExportStateError(
      WifiExportErrorKind.cancelled,
      zh.wifiErrorExportCancelled,
    );
    expect(wifiExportErrorText(cancelled), zh.statusExportCancelled);

    final noConfig = WifiExportStateError(
      WifiExportErrorKind.noConfig,
      zh.wifiErrorNoConfig,
    );
    expect(
      wifiExportErrorText(noConfig),
      '${zh.wifiErrorNoConfig}。${zh.wifiErrorSelfHealAction}',
    );

    AppL10n.apply(const Locale('en'));
    final enCancelled = WifiExportStateError(
      WifiExportErrorKind.cancelled,
      en.wifiErrorExportCancelled,
    );
    expect(wifiExportErrorText(enCancelled), en.statusExportCancelled);
    expect(_hasCjk(wifiExportErrorText(enCancelled)), isFalse);

    final enNoConfig = WifiExportStateError(
      WifiExportErrorKind.noConfig,
      en.wifiErrorNoConfig,
    );
    final enText = wifiExportErrorText(enNoConfig);
    expect(enText, '${en.wifiErrorNoConfig}. ${en.wifiErrorSelfHealAction}');
    expect(_hasCjk(enText), isFalse);
  });

  test('TimeoutException maps to the localized timeout sentence', () {
    final zhText = wifiExportErrorText(TimeoutException('join timed out'));
    expect(zhText, zh.wifiErrorTimeout);
    expect(zhText, '导出超时。请确认设备热点仍可连接后重新导出。');
    expect(zhText, isNot(contains('TimeoutException')));

    AppL10n.apply(const Locale('en'));
    final enText = wifiExportErrorText(TimeoutException('join timed out'));
    expect(enText, en.wifiErrorTimeout);
    expect(_hasCjk(enText), isFalse);
    expect(enText, isNot(contains('join timed out')));
    expect(enText, isNot(contains('TimeoutException')));
  });

  test('PlatformException falls back to the localized generic sentence', () {
    final error = PlatformException(
      code: 'ws-500',
      message: 'connect failed',
      details: 'Error Domain=NSURLErrorDomain Code=-1004',
    );
    final zhText = wifiExportErrorText(error);
    expect(zhText, zh.wifiErrorGeneric);
    expect(zhText, isNot(contains('ws-500')));
    expect(zhText, isNot(contains('NSURLErrorDomain')));

    AppL10n.apply(const Locale('en'));
    final enText = wifiExportErrorText(error);
    expect(enText, en.wifiErrorGeneric);
    expect(_hasCjk(enText), isFalse);
    expect(enText, isNot(contains('ws-500')));
    expect(enText, isNot(contains('NSURLErrorDomain')));
    expect(enText, isNot(contains('Code=')));
  });

  test('UserFacingException renders its catalog message in both locales', () {
    final withAction = UserFacingException(M.exportWavFailed);
    expect(wifiExportErrorText(withAction), zh.errorExportWavFailed);
    expect(
      wifiExportErrorText(withAction),
      isNot(contains(zh.wifiErrorSelfHealAction)),
    );

    final withoutAction = UserFacingException(M.exportFailed);
    expect(wifiExportErrorText(withoutAction), zh.wifiErrorGeneric);

    AppL10n.apply(const Locale('en'));
    expect(wifiExportErrorText(withAction), en.errorExportWavFailed);
    expect(
      wifiExportErrorText(withAction),
      isNot(contains(en.wifiErrorSelfHealAction)),
    );
    final enWithoutAction = wifiExportErrorText(withoutAction);
    expect(enWithoutAction, en.wifiErrorGeneric);
    expect(_hasCjk(enWithoutAction), isFalse);
  });

  test('English mode fails closed for untyped error strings', () {
    AppL10n.apply(const Locale('en'));
    final inputs = <Object?>[
      StateError('网络中断'),
      Exception('设备热点未开启，请先重新导出'),
      _RawError('网络中断'),
      _RawError('unknown error'),
      null,
      '',
    ];
    for (final error in inputs) {
      final text = wifiExportErrorText(error);
      expect(text, en.wifiErrorGeneric, reason: 'input: $error');
      expect(_hasCjk(text), isFalse, reason: 'input: $error');
      final raw = _stripped(error);
      if (raw.isNotEmpty) {
        expect(text, isNot(contains(raw)), reason: 'input: $error');
      }
    }
  });

  test('Chinese compatibility path keeps pass-through and appended actions', () {
    expect(
      wifiExportErrorText(StateError('设备拒绝 Wi‑Fi 配置（flag=3）')),
      zh.wifiErrorRejected,
    );
    expect(
      wifiExportErrorText(StateError('网络中断')),
      '网络中断。请保持设备靠近电脑后重新导出。',
    );
    expect(
      wifiExportErrorText(Exception('设备热点未开启，请先重新导出')),
      '设备热点未开启，请先重新导出',
    );
    expect(
      wifiExportErrorText(StateError('已取消 Wi‑Fi 导出')),
      zh.statusExportCancelled,
    );
    expect(
      wifiExportErrorText(Exception('cancelled')),
      zh.statusExportCancelled,
    );
    expect(
      wifiExportErrorText(
        Exception('WebSocket connect failed: Connection refused'),
      ),
      zh.wifiErrorWebSocket,
    );
    expect(
      wifiExportErrorText(_RawError('unknown error')),
      zh.wifiErrorGeneric,
    );
  });
}
