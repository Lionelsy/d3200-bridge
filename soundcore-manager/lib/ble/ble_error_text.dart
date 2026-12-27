import 'dart:async';

import 'package:flutter/services.dart';

import '../l10n/app_l10n.dart';
import '../l10n/app_messages.dart';

/// User-facing copy for BLE failures: one reason + one action.
///
/// Raw exception text (codes, stack frames, Dart type names) stays in the log
/// via `logAppError`; [errorMessage] only ever receives the result of this
/// function. Chinese domain messages already written for humans pass through,
/// with the retry action appended when they do not carry one.
String get bleGenericErrorText => AppL10n.current.bleErrorGeneric;
String get bleTimeoutErrorText => AppL10n.current.errorDeviceNoResponse;
String get bleRetryAction => AppL10n.current.bleErrorRetryAction;

/// Locale-independent kind of a BLE-layer failure thrown by this app.
///
/// Classification reads this enum instead of the localized copy, so the
/// English messages keep their reason and action.
enum BleFailureKind {
  unsupported,
  permissionDeniedMacos,
  permissionDenied,
  unavailable,
  adapterOff,
  notReady,
  connectCancelled,
  connectInProgress,
  gattDisconnected,
  connectTimeout,
  notConnected,
  writeExportFailed,
  decryptUnavailable,
  sliceDecryptFailed,
  plaintextFrameInvalid,
  sliceConflict,
  missingFileHead,
  noFileHead,
  unexpectedFile,
  publishFailed,
  quarantineFailed,

  /// Copy already mapped by [bleErrorText]; [BleError.message] is final.
  mapped,
}

/// A user-facing BLE failure that carries a locale-independent [kind] while
/// staying a [StateError] (and [Exception]) for existing callers and tests.
class BleError extends StateError implements Exception {
  BleError(this.kind, String message, {bool? includesAction})
    : includesAction = includesAction ?? _kindIncludesAction(kind),
      super(message);

  final BleFailureKind kind;

  /// True when [message] already tells the user what to do next.
  final bool includesAction;
}

bool _kindIncludesAction(BleFailureKind kind) => switch (kind) {
  BleFailureKind.permissionDeniedMacos ||
  BleFailureKind.permissionDenied ||
  BleFailureKind.adapterOff ||
  BleFailureKind.connectInProgress ||
  BleFailureKind.gattDisconnected ||
  BleFailureKind.connectTimeout ||
  BleFailureKind.unexpectedFile ||
  BleFailureKind.publishFailed ||
  BleFailureKind.mapped => true,
  BleFailureKind.unsupported ||
  BleFailureKind.unavailable ||
  BleFailureKind.notReady ||
  BleFailureKind.connectCancelled ||
  BleFailureKind.notConnected ||
  BleFailureKind.writeExportFailed ||
  BleFailureKind.decryptUnavailable ||
  BleFailureKind.sliceDecryptFailed ||
  BleFailureKind.plaintextFrameInvalid ||
  BleFailureKind.sliceConflict ||
  BleFailureKind.missingFileHead ||
  BleFailureKind.noFileHead ||
  BleFailureKind.quarantineFailed => false,
};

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
  if (error is BleError) {
    final message = error.message;
    if (message.isEmpty || _looksTechnical(message)) {
      return bleGenericErrorText;
    }
    return error.includesAction ? message : _appendRetryAction(message);
  }
  if (error is UserFacingException) {
    final message = error.message;
    final text = message.text(AppL10n.current);
    if (text.isEmpty || _looksTechnical(text)) {
      return bleGenericErrorText;
    }
    return message.includesAction ? text : _appendRetryAction(text);
  }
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
  if (!AppL10n.isZh) return bleGenericErrorText;
  if (text.contains('请') || text.contains('重试') || text.contains('重新')) {
    return text;
  }
  return _appendRetryAction(text);
}

bool _looksTechnical(String text) =>
    _technicalMarkers.any((marker) => text.contains(marker));

String _appendRetryAction(String text) {
  final ended = _endSentence(text);
  return AppL10n.isZh ? '$ended$bleRetryAction' : '$ended $bleRetryAction';
}

String _endSentence(String text) {
  const endings = '。！？!?…；;.';
  if (endings.contains(text[text.length - 1])) return text;
  return AppL10n.isZh ? '$text。' : '$text.';
}
