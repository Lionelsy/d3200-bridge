// A public `channel` parameter stays test/readable while the field is private;
// an initializing formal would expose the private name instead.
// ignore_for_file: prefer_initializing_formals

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
  const LoginItemState({required this.status, this.detail});

  final LoginItemStatus status;

  /// Human-readable explanation for [LoginItemStatus.error] /
  /// [LoginItemStatus.unsupported] / [LoginItemStatus.requiresApproval].
  final String? detail;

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
    LoginItemStatus.enabled => '已开启',
    LoginItemStatus.requiresApproval => '已注册，等待系统允许',
    LoginItemStatus.notRegistered => '未开启',
    LoginItemStatus.unsupported => '当前环境不支持自动设置',
    LoginItemStatus.error => '登录项状态异常',
  };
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
///   error>, detail?: String}`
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
      return const LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: '登录项仅在 macOS 可用。',
      );
    }
    try {
      return _decode(
        await _effectiveChannel.invokeMethod<Object?>(statusMethod),
      );
    } on MissingPluginException {
      return const LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。',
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
      return const LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: '登录项仅在 macOS 可用。',
      );
    }
    try {
      return _decode(
        await _effectiveChannel.invokeMethod<Object?>(setEnabledMethod, {
          'enabled': enabled,
        }),
      );
    } on MissingPluginException {
      return const LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。',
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
    if (result is Map) {
      rawValue = result['status'];
      final message = result['detail'];
      detail = message is String && message.trim().isNotEmpty
          ? message.trim()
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
      detail: detail ?? (rawValue == null ? '登录项状态不可用。' : null),
    );
  }

  String _platformDetail(PlatformException error) {
    final message = error.message?.trim();
    final suffix = error.code.trim().isEmpty ? '' : '（${error.code}）';
    if (message != null && message.isNotEmpty) return '$message$suffix';
    return '登录项操作失败$suffix';
  }
}
