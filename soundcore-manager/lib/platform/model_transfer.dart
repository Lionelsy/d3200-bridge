// Dart side of the `soundcore/modelTransfer` native channel.
//
// ignore_for_file: prefer_initializing_formals
//
// The native side only answers read-only environment questions (available
// disk bytes, system proxy settings) and owns the anti-sleep activity token.
// It performs no downloads and no network I/O. Callers must tolerate channel
// failures: methods surface [PlatformException] / [MissingPluginException]
// and the model store converts them into fail-closed states.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native environment queries used by the local model transfer layer.
abstract class ModelTransferPlatform {
  /// Available bytes on the volume containing [path].
  Future<int> availableDiskBytes(String path);

  /// System proxy settings with the optional keys `httpProxy`, `httpPort`,
  /// `httpsProxy`, `httpsPort`, `socksProxy`, `socksPort`, plus
  /// `proxyAutoConfig: true` when only a PAC script is enabled; empty when no
  /// explicit proxy or PAC is configured.
  Future<Map<String, Object?>> systemProxySettings();

  /// Starts an anti-sleep activity and returns its token id.
  Future<int> beginActivity(String reason);

  /// Ends the activity created by [beginActivity]; idempotent.
  Future<void> endActivity(int id);

  static ModelTransferPlatform get instance => _instance;

  static ModelTransferPlatform _instance =
      const MethodChannelModelTransferPlatform();

  /// Replaces the process-wide instance for tests; null restores the default.
  @visibleForTesting
  static set debugInstance(ModelTransferPlatform? value) {
    _instance = value ?? const MethodChannelModelTransferPlatform();
  }
}

/// `soundcore/modelTransfer` method-channel adapter.
///
/// Wire contract (implemented by the macOS Runner):
/// - `availableDiskBytes` `{path: String}` -> `int`;
/// - `systemProxySettings` -> `Map` (empty when no proxy; `proxyAutoConfig:
///   true` for a PAC-only configuration, which the downloader surfaces as an
///   unsupported-proxy hint);
/// - `beginActivity` `{reason: String}` -> `int`;
/// - `endActivity` `{id: int}` -> `null`.
class MethodChannelModelTransferPlatform implements ModelTransferPlatform {
  const MethodChannelModelTransferPlatform({MethodChannel? channel})
    : _channel = channel;

  static const String channelName = 'soundcore/modelTransfer';
  static const String availableDiskBytesMethod = 'availableDiskBytes';
  static const String systemProxySettingsMethod = 'systemProxySettings';
  static const String beginActivityMethod = 'beginActivity';
  static const String endActivityMethod = 'endActivity';

  static const String proxyAutoConfigKey = 'proxyAutoConfig';
  static const List<String> proxyHostKeys = <String>[
    'httpProxy',
    'httpsProxy',
    'socksProxy',
  ];
  static const List<String> proxyPortKeys = <String>[
    'httpPort',
    'httpsPort',
    'socksPort',
  ];

  final MethodChannel? _channel;

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  Future<int> availableDiskBytes(String path) async {
    final reply = await _effectiveChannel.invokeMethod<Object?>(
      availableDiskBytesMethod,
      <String, Object?>{'path': path},
    );
    return _requireInt(reply, availableDiskBytesMethod);
  }

  @override
  Future<Map<String, Object?>> systemProxySettings() async {
    final reply = await _effectiveChannel.invokeMethod<Object?>(
      systemProxySettingsMethod,
    );
    if (reply == null) return <String, Object?>{};
    if (reply is! Map) {
      throw PlatformException(
        code: 'invalid-response',
        message:
            '$systemProxySettingsMethod returned ${reply.runtimeType} '
            'instead of a map',
      );
    }
    final settings = <String, Object?>{};
    for (final key in proxyHostKeys) {
      final value = reply[key];
      if (value is String && value.trim().isNotEmpty) {
        settings[key] = value.trim();
      }
    }
    for (final key in proxyPortKeys) {
      final value = reply[key];
      if (value is int && value > 0 && value <= 65535) {
        settings[key] = value;
      }
    }
    if (reply[proxyAutoConfigKey] == true) {
      settings[proxyAutoConfigKey] = true;
    }
    return settings;
  }

  @override
  Future<int> beginActivity(String reason) async {
    final reply = await _effectiveChannel.invokeMethod<Object?>(
      beginActivityMethod,
      <String, Object?>{'reason': reason},
    );
    return _requireInt(reply, beginActivityMethod);
  }

  @override
  Future<void> endActivity(int id) async {
    await _effectiveChannel.invokeMethod<Object?>(
      endActivityMethod,
      <String, Object?>{'id': id},
    );
  }

  int _requireInt(Object? reply, String method) {
    if (reply is int) return reply;
    throw PlatformException(
      code: 'invalid-response',
      message: '$method returned ${reply.runtimeType} instead of an int',
    );
  }
}
