// A public `channel` parameter stays test/readable while the field is private;
// an initializing formal would expose the private name instead.
// ignore_for_file: prefer_initializing_formals

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Bridge for the two window-behaviour preferences that only the native
/// window can enforce.
///
/// The Dart settings file is the source of user intent. Native keeps its own
/// small cache because it must decide whether to show the main window before
/// Dart is ready; [apply] with `initial: true` lets Dart repair that cache and
/// show the window once, but it must never hide an already visible window
/// (that would produce a flash).
abstract class WindowPreferencesService {
  static WindowPreferencesService instance =
      const MethodChannelWindowPreferencesService();

  @visibleForTesting
  static void debugResetInstance() {
    instance = const MethodChannelWindowPreferencesService();
  }

  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  });

  /// Starts a native macOS window drag for the current mouse-down/drag event.
  Future<bool> startWindowDrag();

  /// Performs the configured macOS titlebar double-click action (zoom/minimize/none).
  Future<bool> titlebarDoubleClick();
}

/// `soundcore/window` bridge.
///
/// Native contract (implemented by the macOS Runner):
/// - method `applyWindowPreferences`
///   - arguments `{silentStart: bool, hideOnClose: bool, initial: bool}`
///   - `initial: true`: update the cache, then show the main window only when
///     `silentStart == false`; never hide it.
///   - `initial: false`: update the cache only; take effect on the next launch
///     (or the next window close, for `hideOnClose`).
/// - method `startWindowDrag` -> `bool`
/// - method `titlebarDoubleClick` -> `bool`
///
/// A missing handler is a no-op in this build: the settings still persist so a
/// later native implementation can consume them.
class MethodChannelWindowPreferencesService
    implements WindowPreferencesService {
  const MethodChannelWindowPreferencesService({MethodChannel? channel})
    : _channel = channel;

  static const String channelName = 'soundcore/window';
  static const String applyMethod = 'applyWindowPreferences';
  static const String startWindowDragMethod = 'startWindowDrag';
  static const String titlebarDoubleClickMethod = 'titlebarDoubleClick';

  final MethodChannel? _channel;

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    if (!Platform.isMacOS) return;
    try {
      await _effectiveChannel.invokeMethod<void>(applyMethod, <String, Object?>{
        'silentStart': silentStart,
        'hideOnClose': hideOnClose,
        'initial': initial,
      });
    } on MissingPluginException {
      debugPrint(
        '[WindowPreferences] native channel unavailable; '
        'cached preferences are only stored in app_settings.json',
      );
    } on PlatformException catch (error) {
      debugPrint('[WindowPreferences] apply failed: $error');
    }
  }

  @override
  Future<bool> startWindowDrag() async {
    if (!Platform.isMacOS) return false;
    try {
      final handled = await _effectiveChannel.invokeMethod<bool>(
        startWindowDragMethod,
      );
      return handled ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error) {
      debugPrint('[WindowPreferences] startWindowDrag failed: $error');
      return false;
    }
  }

  @override
  Future<bool> titlebarDoubleClick() async {
    if (!Platform.isMacOS) return false;
    try {
      final handled = await _effectiveChannel.invokeMethod<bool>(
        titlebarDoubleClickMethod,
      );
      return handled ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error) {
      debugPrint('[WindowPreferences] titlebarDoubleClick failed: $error');
      return false;
    }
  }
}
