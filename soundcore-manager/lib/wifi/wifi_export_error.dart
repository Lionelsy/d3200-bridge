import 'dart:async';

/// A Wi-Fi export failure with user-facing copy and the original cause.
///
/// [message] is safe to show (one reason + one action); [cause] is for the log
/// only. [toString] keeps both so `logAppError` preserves the raw exception.
class WifiExportFailure implements Exception {
  const WifiExportFailure(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'WifiExportFailure: $message'
      : 'WifiExportFailure: $message (cause: $cause)';
}

/// The device never answered 1A05, so no hotspot exists to join yet.
const String softApTimeoutMessage = '设备热点没有就绪，请重新开始导出。';

/// The device's WebSocket closed (or errored) while a file was still in
/// flight, so waiting for the per-file deadline would leave the UI stuck.
const String wifiLinkLostMessage = '与设备的连接已断开，导出没有完成。请确认设备热点仍可连接后重新导出。';

/// Safe fallback for an untranslated or technical Wi-Fi failure.
const String wifiExportGenericText = '导出失败。请保持设备靠近电脑后重新导出。';

const String _timeoutText = '导出超时。请确认设备热点仍可连接后重新导出。';
const String _webSocketText = '无法连接设备热点，导出没有开始。请确认已加入设备热点后重新导出。';
const String _cancelledText = '已取消导出';
const String _rejectedText = '设备拒绝了 Wi-Fi 配置，请重新开始导出。';
const String _selfHealAction = '请保持设备靠近电脑后重新导出。';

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

/// Maps any Wi-Fi export exception to a single actionable sentence.
String wifiExportErrorText(Object? error) {
  if (error is WifiExportFailure) return error.message;
  if (error is TimeoutException) return _timeoutText;

  var text = error?.toString().trim() ?? '';
  if (text.contains('已取消')) return _cancelledText;
  if (text.contains('WebSocket connect failed')) return _webSocketText;
  text = text
      .replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
        '',
      )
      .trim();
  if (text.toLowerCase() == 'cancelled') return _cancelledText;
  if (text.isEmpty) return wifiExportGenericText;
  if (_looksTechnical(text)) return wifiExportGenericText;
  if (text.contains('设备拒绝')) return _rejectedText;
  if (!RegExp(_cjk).hasMatch(text)) return wifiExportGenericText;
  if (text.contains('请') || text.contains('重试') || text.contains('重新')) {
    return text;
  }
  return '${_endSentence(text)}$_selfHealAction';
}

bool _looksTechnical(String text) =>
    _technicalMarkers.any((marker) => text.contains(marker));

String _endSentence(String text) {
  const endings = '。！？!?…；;.';
  if (endings.contains(text[text.length - 1])) return text;
  return '$text。';
}
