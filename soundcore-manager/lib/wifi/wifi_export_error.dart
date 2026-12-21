import 'dart:async';

import '../l10n/app_l10n.dart';
import '../l10n/app_messages.dart';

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

/// Locale-independent kind of a Wi-Fi export error thrown as a [StateError].
///
/// Classification reads this enum instead of the localized copy, so the
/// English messages keep their reason and action.
enum WifiExportErrorKind {
  cancelled,
  rejected,
  noConfig,
  decryptUnavailable,
  noFileHead,
  sliceDecryptFailed,
  dataNotDecrypted,
  sliceOutOfRange,
  sliceConflict,
  sliceSequence,
  fileNotFound,
  noFileData,
  unknownLength,
  incompleteFile,
  incompleteFileBytes,
  unexpectedFile,
}

/// A user-facing Wi-Fi export error that carries a locale-independent [kind]
/// while staying a [StateError] (and [Exception]) for existing callers/tests.
class WifiExportStateError extends StateError implements Exception {
  WifiExportStateError(this.kind, String message)
    : includesAction = _kindIncludesAction(kind),
      super(message);

  final WifiExportErrorKind kind;

  /// True when [message] already tells the user what to do next.
  final bool includesAction;
}

bool _kindIncludesAction(WifiExportErrorKind kind) => switch (kind) {
  WifiExportErrorKind.rejected ||
  WifiExportErrorKind.noFileData ||
  WifiExportErrorKind.unexpectedFile => true,
  WifiExportErrorKind.cancelled ||
  WifiExportErrorKind.noConfig ||
  WifiExportErrorKind.decryptUnavailable ||
  WifiExportErrorKind.noFileHead ||
  WifiExportErrorKind.sliceDecryptFailed ||
  WifiExportErrorKind.dataNotDecrypted ||
  WifiExportErrorKind.sliceOutOfRange ||
  WifiExportErrorKind.sliceConflict ||
  WifiExportErrorKind.sliceSequence ||
  WifiExportErrorKind.fileNotFound ||
  WifiExportErrorKind.unknownLength ||
  WifiExportErrorKind.incompleteFile ||
  WifiExportErrorKind.incompleteFileBytes => false,
};

/// The device never answered 1A05, so no hotspot exists to join yet.
String get softApTimeoutMessage => AppL10n.current.wifiErrorSoftApTimeout;

/// The device's WebSocket closed (or errored) while a file was still in
/// flight, so waiting for the per-file deadline would leave the UI stuck.
String get wifiLinkLostMessage => AppL10n.current.wifiErrorLinkLost;

/// Safe fallback for an untranslated or technical Wi-Fi failure.
String get wifiExportGenericText => AppL10n.current.wifiErrorGeneric;

String get _timeoutText => AppL10n.current.wifiErrorTimeout;
String get _webSocketText => AppL10n.current.wifiErrorWebSocket;
String get _cancelledText => AppL10n.current.statusExportCancelled;
String get _rejectedText => AppL10n.current.wifiErrorRejected;
String get _selfHealAction => AppL10n.current.wifiErrorSelfHealAction;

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
  if (error is WifiExportStateError) {
    if (error.kind == WifiExportErrorKind.cancelled) return _cancelledText;
    if (error.kind == WifiExportErrorKind.rejected) return _rejectedText;
    final message = error.message;
    if (message.isEmpty || _looksTechnical(message)) {
      return wifiExportGenericText;
    }
    return error.includesAction ? message : _appendSelfHealAction(message);
  }
  if (error is UserFacingException) {
    final message = error.message;
    final text = message.text(AppL10n.current);
    if (text.isEmpty || _looksTechnical(text)) {
      return wifiExportGenericText;
    }
    return message.includesAction ? text : _appendSelfHealAction(text);
  }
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
  if (!AppL10n.isZh) return wifiExportGenericText;
  if (text.contains('请') || text.contains('重试') || text.contains('重新')) {
    return text;
  }
  return _appendSelfHealAction(text);
}

bool _looksTechnical(String text) =>
    _technicalMarkers.any((marker) => text.contains(marker));

String _appendSelfHealAction(String text) {
  final ended = _endSentence(text);
  return AppL10n.isZh ? '$ended$_selfHealAction' : '$ended $_selfHealAction';
}

String _endSentence(String text) {
  const endings = '。！？!?…；;.';
  if (endings.contains(text[text.length - 1])) return text;
  return AppL10n.isZh ? '$text。' : '$text.';
}
