import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Narrow read-only signal for whether the native main window is visible.
///
/// A menu-bar app can hide its main window while the app lifecycle still
/// reports `resumed` or `inactive`. This service mirrors the real window
/// visibility over the existing `soundcore/window` channel: one query method
/// returns the current state and one native push reports changes. `null`
/// means the state is unknown, for example when the channel is unavailable.
abstract class MainWindowVisibility {
  /// Latest known native visibility, or `null` while unknown.
  ValueListenable<bool?> get visibility;

  /// Asks the native side once for the current visibility. Never throws.
  Future<bool?> read();

  /// Registers a caller. The native push handler stays installed while at
  /// least one caller is attached.
  void attach();

  /// Releases a caller. The handler is removed and the signal cleared when
  /// the last caller detaches.
  void detach();

  static MainWindowVisibility get instance =>
      _overrideInstance ??
      (_productionInstance ??= MethodChannelMainWindowVisibility());

  static MainWindowVisibility? _overrideInstance;
  static MethodChannelMainWindowVisibility? _productionInstance;

  @visibleForTesting
  static void debugOverrideInstance(MainWindowVisibility? instance) {
    _overrideInstance = instance;
  }

  @visibleForTesting
  static void debugReset() {
    _overrideInstance = null;
    _productionInstance?._reset();
  }
}

/// `soundcore/window` bridge for the main-window visibility signal.
///
/// Native contract:
/// - method `mainWindowVisible` → `{visible: bool}`
/// - push `windowVisibilityChanged` → `{visible: bool}`
class MethodChannelMainWindowVisibility implements MainWindowVisibility {
  MethodChannelMainWindowVisibility({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'soundcore/window';
  static const String visibleMethod = 'mainWindowVisible';
  static const String visibilityChangedEvent = 'windowVisibilityChanged';

  final MethodChannel _channel;
  final ValueNotifier<bool?> _visibility = ValueNotifier<bool?>(null);

  int _attachCount = 0;
  int _session = 0;
  int _pushRevision = 0;
  bool _warnedUnavailable = false;

  @override
  ValueListenable<bool?> get visibility => _visibility;

  @override
  void attach() {
    if (!Platform.isMacOS) return;
    _attachCount++;
    if (_attachCount > 1) return;
    _session++;
    _pushRevision = 0;
    _visibility.value = null;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  @override
  void detach() {
    if (_attachCount == 0) return;
    _attachCount--;
    if (_attachCount > 0) return;
    _session++;
    _pushRevision = 0;
    _channel.setMethodCallHandler(null);
    _visibility.value = null;
  }

  @override
  Future<bool?> read() async {
    if (!Platform.isMacOS) return null;
    final session = _session;
    final revision = _pushRevision;
    Object? reply;
    try {
      reply = await _channel.invokeMethod<Object?>(visibleMethod);
    } on MissingPluginException {
      if (!_warnedUnavailable) {
        _warnedUnavailable = true;
        debugPrint(
          '[MainWindowVisibility] native window visibility channel unavailable',
        );
      }
      return _visibility.value;
    } on PlatformException {
      return _visibility.value;
    } catch (_) {
      return _visibility.value;
    }
    if (session != _session || revision != _pushRevision) {
      return _visibility.value;
    }
    final parsed = _parseVisible(reply);
    if (parsed == null) return _visibility.value;
    _visibility.value = parsed;
    return _visibility.value;
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (_attachCount == 0) return null;
    if (call.method != visibilityChangedEvent) return null;
    final parsed = _parseVisible(call.arguments);
    if (parsed == null) return null;
    _pushRevision++;
    _visibility.value = parsed;
    return null;
  }

  static bool? _parseVisible(Object? payload) {
    if (payload is! Map) return null;
    final visible = payload['visible'];
    return visible is bool ? visible : null;
  }

  void _reset() {
    _attachCount = 0;
    _session++;
    _pushRevision = 0;
    _channel.setMethodCallHandler(null);
    _visibility.value = null;
    _warnedUnavailable = false;
  }
}
