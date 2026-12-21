// A public `channel` parameter stays test/readable while the field is private;
// an initializing formal would expose the private name instead.
// ignore_for_file: prefer_initializing_formals

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../l10n/app_l10n.dart';

/// Why macOS could not offer or complete the requested login-item state.
///
/// The raw values are the ASCII reason codes sent by the native side; they are
/// never translated and unknown codes are ignored.
enum LoginItemReason {
  requiresApproval,
  macos12,
  notInApplications,
  invalidSignature,
  operationFailed,
  unavailable;

  static LoginItemReason? parse(Object? raw) {
    if (raw is! String) return null;
    for (final value in values) {
      if (value.name == raw) return value;
    }
    return null;
  }
}

/// How macOS currently treats this app as a login item.
///
/// This is always a *system* answer. The app deliberately does not persist a
/// `launchAtLogin` intent in `app_settings.json`: an intent must never be
/// displayed as if registration had succeeded.
enum LoginItemStatus {
  /// Registered and enabled; macOS will launch the app at login.
  enabled,

  /// Registered, but the user must still allow it in System Settings.
  requiresApproval,

  /// Not registered. This includes SMAppService's `notFound`: retrying is
  /// allowed (and may succeed once the app is in /Applications), so the switch
  /// must not become permanently dead.
  notRegistered,

  /// macOS 12, a non-macOS host, or a build without the native channel.
  unsupported,

  /// The system answered with an error (for example an ad-hoc signature).
  error,
}

/// Snapshot of the platform login-item state plus an optional actionable hint.
@immutable
class LoginItemState {
  const LoginItemState({
    required this.status,
    this.detail,
    this.reason,
    this.errorText,
    this.errorCode,
  });

  final LoginItemStatus status;

  /// Human-readable explanation for [LoginItemStatus.error] /
  /// [LoginItemStatus.unsupported] / [LoginItemStatus.requiresApproval].
  final String? detail;

  /// Machine-readable reason code from the native side, when present.
  final LoginItemReason? reason;

  /// The original system error text for [LoginItemReason.operationFailed].
  final String? errorText;

  /// ASCII `"<domain> <code>"` suffix for [LoginItemReason.operationFailed],
  /// formatted with the active locale's brackets when displayed.
  final String? errorCode;

  /// The switch is "on" for both enabled and requiresApproval: the app is
  /// registered, but the latter still needs the user's approval.
  bool get isEnabled =>
      status == LoginItemStatus.enabled ||
      status == LoginItemStatus.requiresApproval;

  /// A switch flip only makes sense for the three states where the system can
  /// accept a register/unregister request.
  bool get canToggle =>
      status == LoginItemStatus.enabled ||
      status == LoginItemStatus.requiresApproval ||
      status == LoginItemStatus.notRegistered;

  String get label => switch (status) {
    LoginItemStatus.enabled => AppL10n.current.loginItemLabelEnabled,
    LoginItemStatus.requiresApproval =>
      AppL10n.current.loginItemLabelRequiresApproval,
    LoginItemStatus.notRegistered => AppL10n.current.loginItemLabelNotRegistered,
    LoginItemStatus.unsupported => AppL10n.current.loginItemLabelUnsupported,
    LoginItemStatus.error => AppL10n.current.loginItemLabelError,
  };

  /// The detail text in the requested language. Native reason codes win over
  /// the legacy `detail` string; without a reason code the detail is returned
  /// unchanged.
  String? localizedDetail(AppLocalizations l) {
    return switch (reason) {
      LoginItemReason.requiresApproval => l.loginItemRequiresApproval,
      LoginItemReason.macos12 => l.loginItemMacos12,
      LoginItemReason.notInApplications => l.loginItemNotInApplications,
      LoginItemReason.invalidSignature => l.loginItemInvalidSignature,
      LoginItemReason.operationFailed => _localizedOperationFailed(l),
      LoginItemReason.unavailable => l.loginItemUnavailable,
      null => detail,
    };
  }

  String? _localizedOperationFailed(AppLocalizations l) {
    final error = errorText?.trim();
    if (error != null && error.isNotEmpty) {
      final code = errorCode?.trim();
      final formatted = code != null && code.isNotEmpty
          ? l.loginItemPlatformErrorWithMessage(error, code)
          : error;
      return l.loginItemOperationFailed(formatted);
    }
    return detail;
  }
}

/// Contract for the macOS login-item adapter. Tests inject a fake; the
/// production adapter is [MethodChannelLoginItemService].
abstract class LoginItemService {
  /// Reads the current system status. Never registers or unregisters.
  Future<LoginItemState> readStatus();

  /// Requests register/unregister. Callers must re-read [readStatus] after
  /// this: the system status, not the request result, is the display source.
  Future<LoginItemState> setEnabled(bool enabled);

  /// Opens System Settings → General → Login Items. Returns whether the
  /// request was handed to the system.
  Future<bool> openSystemSettings();
}

/// `soundcore/loginItem` bridge.
///
/// Native contract (implemented by the macOS Runner):
/// - `status` → `{status: <enabled|requiresApproval|notRegistered|unsupported|
///   error>, detail?: String, reason?: <requiresApproval|macos12|
///   notInApplications|invalidSignature|operationFailed|unavailable>,
///   errorText?: String, errorCode?: String}`
/// - `setEnabled` with `{enabled: bool}` → same shape
/// - `openSettings` → bool
///
/// A missing native handler is reported as [LoginItemStatus.unsupported], not
/// as a silent failure, so the UI can point at the manual System Settings path.
class MethodChannelLoginItemService implements LoginItemService {
  const MethodChannelLoginItemService({MethodChannel? channel})
    : _channel = channel;

  static const String channelName = 'soundcore/loginItem';
  static const String statusMethod = 'status';
  static const String setEnabledMethod = 'setEnabled';
  static const String openSettingsMethod = 'openSettings';

  final MethodChannel? _channel;

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  Future<LoginItemState> readStatus() async {
    if (!Platform.isMacOS) {
      return LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: AppL10n.current.loginItemOnlyOnMacos,
      );
    }
    try {
      return _decode(
        await _effectiveChannel.invokeMethod<Object?>(statusMethod),
      );
    } on MissingPluginException {
      return LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: AppL10n.current.loginItemChannelUnavailable,
      );
    } on PlatformException catch (error) {
      return LoginItemState(
        status: LoginItemStatus.error,
        detail: _platformDetail(error),
      );
    }
  }

  @override
  Future<LoginItemState> setEnabled(bool enabled) async {
    if (!Platform.isMacOS) {
      return LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: AppL10n.current.loginItemOnlyOnMacos,
      );
    }
    try {
      return _decode(
        await _effectiveChannel.invokeMethod<Object?>(setEnabledMethod, {
          'enabled': enabled,
        }),
      );
    } on MissingPluginException {
      return LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: AppL10n.current.loginItemChannelUnavailable,
      );
    } on PlatformException catch (error) {
      return LoginItemState(
        status: LoginItemStatus.error,
        detail: _platformDetail(error),
      );
    }
  }

  @override
  Future<bool> openSystemSettings() async {
    if (!Platform.isMacOS) return false;
    try {
      final result = await _effectiveChannel.invokeMethod<Object?>(
        openSettingsMethod,
      );
      return result == true;
    } on MissingPluginException {
      debugPrint('[LoginItem] native channel unavailable');
      return false;
    } on PlatformException catch (error) {
      debugPrint('[LoginItem] open settings failed: $error');
      return false;
    }
  }

  /// Decodes the map contract above. A bare status string is also accepted so
  /// a minimal native implementation stays compatible.
  LoginItemState _decode(Object? result) {
    Object? rawValue;
    String? detail;
    LoginItemReason? reason;
    String? errorText;
    String? errorCode;
    if (result is Map) {
      rawValue = result['status'];
      final message = result['detail'];
      detail = message is String && message.trim().isNotEmpty
          ? message.trim()
          : null;
      reason = LoginItemReason.parse(result['reason']);
      final error = result['errorText'];
      errorText = error is String && error.trim().isNotEmpty
          ? error.trim()
          : null;
      final code = result['errorCode'];
      errorCode = code is String && code.trim().isNotEmpty
          ? code.trim()
          : null;
    } else {
      rawValue = result;
    }

    final status = switch (rawValue) {
      'enabled' => LoginItemStatus.enabled,
      'requiresApproval' => LoginItemStatus.requiresApproval,
      'notRegistered' || 'notFound' => LoginItemStatus.notRegistered,
      'unsupported' => LoginItemStatus.unsupported,
      'error' => LoginItemStatus.error,
      // Defensive aliases for a native side that forwards the raw
      // SMAppServiceStatus values instead of the string contract.
      1 => LoginItemStatus.enabled,
      2 => LoginItemStatus.requiresApproval,
      0 || 3 => LoginItemStatus.notRegistered,
      _ => LoginItemStatus.error,
    };
    return LoginItemState(
      status: status,
      detail:
          detail ??
          (rawValue == null
              ? AppL10n.current.loginItemStatusUnavailable
              : null),
      reason: reason,
      errorText: errorText,
      errorCode: errorCode,
    );
  }

  String _platformDetail(PlatformException error) {
    final l = AppL10n.current;
    final message = error.message?.trim();
    final code = error.code;
    final hasCode = code.trim().isNotEmpty;
    if (message != null && message.isNotEmpty) {
      return hasCode
          ? l.loginItemPlatformErrorWithMessage(message, code)
          : message;
    }
    return hasCode
        ? l.loginItemPlatformError(code)
        : l.loginItemPlatformErrorGeneric;
  }
}
