import 'dart:async';

import 'package:flutter/services.dart';

/// User-facing copy for BLE failures: one reason + one action.
///
/// Raw exception text (codes, stack frames, Dart type names) stays in the log
/// via `logAppError`; [errorMessage] only ever receives the result of this
/// function. Chinese domain messages already written for humans pass through,
/// with the retry action appended when they do not carry one.
const String bleGenericErrorText = '设备通信中断，请重新连接';
const String bleTimeoutErrorText = '设备无响应，请重新连接';
const String bleRetryAction = '请重试或重新连接设备。';

const _cjk = r'[\u3400-\u4dbf\u4e00-\u9fff]';

/// Technical fragments that must never reach a user-facing field.
const _technicalMarkers = <String>[
  'PlatformException',
  'Error Domain=',
  'Code=',
  'errno',
  '.dart:',
  '#0',
  'Instance of',
  'Bad state',
  'StateError',
  'TimeoutException',
  'SocketException',
  'WebSocketException',
  'HandshakeException',
];

/// Maps any BLE-layer exception to a single actionable sentence.
String bleErrorText(Object? error) {
  if (error is TimeoutException) return bleTimeoutErrorText;
  if (error is PlatformException) return bleGenericErrorText;

  var text = error?.toString().trim() ?? '';
  text = text
      .replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
        '',
      )
      .trim();
  if (text.isEmpty) return bleGenericErrorText;
  if (_looksTechnical(text)) return bleGenericErrorText;
  if (!RegExp(_cjk).hasMatch(text)) return bleGenericErrorText;
  if (text.contains('请') || text.contains('重试') || text.contains('重新')) {
    return text;
  }
  return '${_endSentence(text)}$bleRetryAction';
}

bool _looksTechnical(String text) =>
    _technicalMarkers.any((marker) => text.contains(marker));

String _endSentence(String text) {
  const endings = '。！？!?…；;.';
  if (endings.contains(text[text.length - 1])) return text;
  return '$text。';
}
