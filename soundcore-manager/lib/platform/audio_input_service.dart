// A public `channel` parameter stays test/readable while the field is private;
// an initializing formal would expose the private name instead.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../l10n/app_l10n.dart';
import '../state/app_settings_store.dart';
import 'system_notification.dart';

/// Process-wide auto-restore switch cache. Every adapter shares it; the
/// settings file stays the source of truth, this is only the last known value.
bool _autoRestoreValue = false;
bool _autoRestoreLoaded = false;

/// Bumped on every explicit write so an in-flight store read that started
/// earlier cannot overwrite a newer choice.
int _autoRestoreRevision = 0;

/// One read of the macOS default-input probe (`soundcore/audioInput`).
///
/// The identity decision belongs to the native side: it resolves the virtual
/// microphone through the HAL plug-in bundle ID and compares `AudioDeviceID`s
/// against the system default input. [defaultInputName] is display-only — the
/// Bluetooth device and the virtual microphone can share a name, so no Dart
/// code may compare it to decide whether the default input is the virtual one.
///
/// [isDefault] is tri-state on purpose: `null` means "the system default input
/// could not be read". An unknown default input is fail-closed and never shows
/// a warning.
@immutable
class AudioInputStatus {
  const AudioInputStatus({
    required this.supported,
    required this.pluginInstalled,
    required this.isDefault,
    this.deviceId,
    this.defaultInputName,
  });

  /// The conservative initial state: nothing is known, nothing is claimed.
  const AudioInputStatus.unknown()
    : supported = false,
      pluginInstalled = false,
      isDefault = null,
      deviceId = null,
      defaultInputName = null;

  /// True when the native probe could read the system HAL at all.
  final bool supported;

  /// True when the virtual-microphone driver plug-in is present.
  final bool pluginInstalled;

  /// The plug-in's first device with input streams.
  final int? deviceId;

  /// Whether [deviceId] *is* the system default input; `null` = unreadable.
  final bool? isDefault;

  /// Display only; never used to identify the virtual microphone.
  final String? defaultInputName;

  /// A usable virtual microphone exists and the default input is a known,
  /// different device. Every warning surface gates on this one predicate.
  bool get needsAttention =>
      supported && pluginInstalled && deviceId != null && isDefault == false;

  /// Decodes one channel reply. Every malformed field degrades to a more
  /// conservative value instead of throwing; a non-map payload is fully
  /// unknown.
  static AudioInputStatus fromChannel(Object? raw) {
    if (raw is! Map) return const AudioInputStatus.unknown();
    final supported = raw['supported'] == true;
    final pluginInstalled = supported && raw['pluginInstalled'] == true;
    final rawDevice = raw['deviceID'];
    final deviceId = pluginInstalled && rawDevice is int ? rawDevice : null;
    // `isDefault` survives a missing device: the native probe reports `false`
    // when the driver is absent (the system default really is another device),
    // and only a usable device can raise attention.
    final rawDefault = raw['isDefault'];
    final isDefault = rawDefault is bool ? rawDefault : null;
    final rawName = raw['defaultInputName'];
    final name = rawName is String ? rawName.trim() : '';
    return AudioInputStatus(
      supported: supported,
      pluginInstalled: pluginInstalled,
      deviceId: deviceId,
      isDefault: isDefault,
      defaultInputName: name.isEmpty ? null : name,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AudioInputStatus &&
      other.supported == supported &&
      other.pluginInstalled == pluginInstalled &&
      other.deviceId == deviceId &&
      other.isDefault == isDefault &&
      other.defaultInputName == defaultInputName;

  @override
  int get hashCode => Object.hash(
    supported,
    pluginInstalled,
    deviceId,
    isDefault,
    defaultInputName,
  );
}

/// Contract for the macOS default-input adapter. Tests inject a fake; the
/// production adapter is [MethodChannelAudioInputService].
abstract class AudioInputService {
  /// Starts the status feed and reports every status change. Must be
  /// idempotent: a second call only replaces the callback.
  ///
  /// Only the controller-owned adapter may call this: the native channel name
  /// has one incoming call handler, so a second started instance would take
  /// over delivery.
  void start(void Function(AudioInputStatus) onChange);

  /// Stops the status feed and releases the native push subscription.
  /// Idempotent.
  void stop();

  /// Reads one fresh status. Never throws.
  Future<AudioInputStatus> refresh();

  /// One attempt to make the virtual microphone the system default input.
  /// `false` means "not switched"; callers fall back to System Settings.
  Future<bool> setDefault();

  /// Opens System Settings → Sound → Input. Returns whether the request was
  /// handed to the system.
  Future<bool> openSettings();

  void dispose();

  /// The cached automatic default-input guard switch. Shared by every adapter;
  /// `false` until loaded or seeded.
  bool get autoRestoreDefaultInput;

  /// Loads the switch from the settings store once per process and pushes the
  /// value to the native side on every call. Never throws.
  Future<bool> ensureAutoRestoreLoaded();

  /// Updates the cached switch immediately, persists only that key and pushes
  /// the value to the native side. Never throws.
  Future<void> setAutoRestoreDefaultInput(bool value);

  /// Seeds the cache from a snapshot the caller already loaded. Never touches
  /// the settings store; still pushes the value to the native side.
  void seedAutoRestoreDefaultInput(bool value);

  /// Test seam: clears the shared switch cache.
  @visibleForTesting
  static void debugResetInstanceState() {
    _autoRestoreValue = false;
    _autoRestoreLoaded = false;
    _autoRestoreRevision += 1;
  }
}

/// `soundcore/audioInput` bridge.
///
/// Native contract (implemented by the macOS Runner):
/// - `status` → `{supported: bool, pluginInstalled: bool, deviceID?: int,
///   isDefault?: bool, defaultInputName?: String}`
/// - `setDefault` → bool (one attempt; the sandbox write is unverified)
/// - `openSettings` → bool (the Sound settings pane deep link)
/// - `setAutoRestore` ← bool → the applied bool
/// - `subscribe` / `unsubscribe` → true (idempotent)
/// - native pushes: `statusChanged` (the status dictionary) and
///   `autoRestorePaused` (no arguments, once per breaker trip)
///
/// The status feed is pushed natively; a 60 s poll stays as the outer safety
/// net. A missing handler or a platform failure is reported as the unknown
/// status / `false`, never as a fabricated success.
class MethodChannelAudioInputService implements AudioInputService {
  MethodChannelAudioInputService({
    MethodChannel? channel,
    Future<bool> Function()? readAutoRestore,
    Future<void> Function(bool value)? writeAutoRestore,
  }) : _channel = channel,
       _readAutoRestore = readAutoRestore,
       _writeAutoRestore = writeAutoRestore;

  static const String channelName = 'soundcore/audioInput';
  static const String statusMethod = 'status';
  static const String setDefaultMethod = 'setDefault';
  static const String openSettingsMethod = 'openSettings';
  static const String setAutoRestoreMethod = 'setAutoRestore';
  static const String subscribeMethod = 'subscribe';
  static const String unsubscribeMethod = 'unsubscribe';
  static const String statusChangedEvent = 'statusChanged';
  static const String autoRestorePausedEvent = 'autoRestorePaused';

  /// Copy for the breaker alert; the length and the settings pointer are
  /// required parts of the notice. Resolved in the active locale at read time.
  static String get inputGuardPausedTitle =>
      AppL10n.current.inputGuardPausedTitle;
  static String get inputGuardPausedBody => AppL10n.current.inputGuardPausedBody;

  /// The guard reads are pushed natively; this poll is the outer safety net
  /// and the only status source for a build without the native listener.
  static const Duration pollInterval = Duration(seconds: 60);

  final MethodChannel? _channel;
  final Future<bool> Function()? _readAutoRestore;
  final Future<void> Function(bool value)? _writeAutoRestore;
  Timer? _timer;
  void Function(AudioInputStatus)? _onChange;
  AudioInputStatus _last = const AudioInputStatus.unknown();
  bool _disposed = false;
  bool _stopped = false;
  bool _subscribed = false;
  bool _handlerInstalled = false;

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  bool get autoRestoreDefaultInput => _autoRestoreValue;

  @override
  void start(void Function(AudioInputStatus) onChange) {
    if (!Platform.isMacOS) return;
    _onChange = onChange;
    if (_timer != null) return;
    _stopped = false;
    _last = const AudioInputStatus.unknown();
    // Subscribe before the first read so a native push that lands while the
    // poll is in flight is not lost.
    _effectiveChannel.setMethodCallHandler(_handleNativeCall);
    _handlerInstalled = true;
    unawaited(_startSubscription());
    unawaited(_poll());
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_poll()));
  }

  @override
  void stop() {
    _timer?.cancel();
    _timer = null;
    _onChange = null;
    _last = const AudioInputStatus.unknown();
    _stopped = true;
    if (_handlerInstalled) {
      _effectiveChannel.setMethodCallHandler(null);
      _handlerInstalled = false;
    }
    if (_subscribed) {
      _subscribed = false;
      unawaited(_invokeSwallowing(unsubscribeMethod));
    }
  }

  @override
  Future<AudioInputStatus> refresh() async {
    if (!Platform.isMacOS) return const AudioInputStatus.unknown();
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(statusMethod);
      return AudioInputStatus.fromChannel(reply);
    } on MissingPluginException {
      return const AudioInputStatus.unknown();
    } on PlatformException catch (error) {
      debugPrint('[AudioInput] status failed: $error');
      return const AudioInputStatus.unknown();
    } catch (error) {
      debugPrint('[AudioInput] status failed: $error');
      return const AudioInputStatus.unknown();
    }
  }

  @override
  Future<bool> setDefault() async {
    if (!Platform.isMacOS) return false;
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        setDefaultMethod,
      );
      return reply == true;
    } on MissingPluginException {
      debugPrint('[AudioInput] native channel unavailable');
      return false;
    } on PlatformException catch (error) {
      debugPrint('[AudioInput] setDefault failed: $error');
      return false;
    } catch (error) {
      debugPrint('[AudioInput] setDefault failed: $error');
      return false;
    }
  }

  @override
  Future<bool> openSettings() async {
    if (!Platform.isMacOS) return false;
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        openSettingsMethod,
      );
      return reply == true;
    } on MissingPluginException {
      debugPrint('[AudioInput] native channel unavailable');
      return false;
    } on PlatformException catch (error) {
      debugPrint('[AudioInput] open settings failed: $error');
      return false;
    } catch (error) {
      debugPrint('[AudioInput] open settings failed: $error');
      return false;
    }
  }

  @override
  Future<bool> ensureAutoRestoreLoaded() async {
    if (!_autoRestoreLoaded) {
      final revision = _autoRestoreRevision;
      try {
        final value = await _readAutoRestoreValue();
        // A toggle or seed that landed while the read was in flight is newer
        // than the persisted snapshot; it must not be undone.
        if (_autoRestoreRevision == revision) {
          _autoRestoreValue = value;
          _autoRestoreLoaded = true;
        }
      } catch (error) {
        debugPrint('[AudioInput] auto-restore load failed: $error');
      }
    }
    await _pushAutoRestore();
    return _autoRestoreValue;
  }

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    _autoRestoreValue = value;
    _autoRestoreLoaded = true;
    _autoRestoreRevision += 1;
    try {
      await _writeAutoRestoreValue(value);
    } catch (error) {
      debugPrint('[AudioInput] auto-restore write failed: $error');
    }
    await _pushAutoRestore();
  }

  @override
  void seedAutoRestoreDefaultInput(bool value) {
    _autoRestoreValue = value;
    _autoRestoreLoaded = true;
    _autoRestoreRevision += 1;
    unawaited(_pushAutoRestore());
  }

  @override
  void dispose() {
    stop();
    _disposed = true;
  }

  Future<bool> _readAutoRestoreValue() async {
    final read = _readAutoRestore;
    if (read != null) return read();
    final settings = await AppSettingsStore.load();
    return settings.autoRestoreDefaultInput;
  }

  Future<void> _writeAutoRestoreValue(bool value) async {
    final write = _writeAutoRestore;
    if (write != null) {
      await write(value);
      return;
    }
    await AppSettingsStore.update(
      (current) => current.copyWith(autoRestoreDefaultInput: value),
      strict: true,
    );
  }

  Future<void> _pushAutoRestore() async {
    await _invokeSwallowing(setAutoRestoreMethod, _autoRestoreValue);
  }

  Future<void> _startSubscription() async {
    final reply = await _invokeSwallowing(subscribeMethod);
    if (reply != true) return;
    if (_stopped || _disposed) {
      await _invokeSwallowing(unsubscribeMethod);
      return;
    }
    _subscribed = true;
  }

  /// Every outbound call goes through here: query and change APIs never throw,
  /// and a missing or failing native handler degrades to a null reply.
  Future<Object?> _invokeSwallowing(
    String method, [
    Object? arguments,
  ]) async {
    if (!Platform.isMacOS) return null;
    try {
      return await _effectiveChannel.invokeMethod<Object?>(method, arguments);
    } on MissingPluginException {
      debugPrint('[AudioInput] native channel unavailable ($method)');
      return null;
    } on PlatformException catch (error) {
      debugPrint('[AudioInput] $method failed: $error');
      return null;
    } catch (error) {
      debugPrint('[AudioInput] $method failed: $error');
      return null;
    }
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (_stopped || _disposed) return null;
    switch (call.method) {
      case statusChangedEvent:
        final next = AudioInputStatus.fromChannel(call.arguments);
        if (next == _last) return null;
        _last = next;
        _onChange?.call(next);
        break;
      case autoRestorePausedEvent:
        _notifyAutoRestorePaused();
        break;
      default:
        // Unknown native methods are ignored so a newer host cannot break an
        // older adapter.
        break;
    }
    return null;
  }

  void _notifyAutoRestorePaused() {
    try {
      unawaited(
        SystemNotifications.instance
            .notify(
              AppNotificationKind.inputGuardPaused,
              title: inputGuardPausedTitle,
              body: inputGuardPausedBody,
            )
            .catchError((Object error) {
              debugPrint('[AudioInput] pause alert failed');
            }),
      );
    } catch (error) {
      debugPrint('[AudioInput] pause alert failed');
    }
  }

  /// One poll. Only a real change reaches the callback: the status changes at
  /// human speed, and the controller renders it (narrow signal, compare before
  /// notifying).
  Future<void> _poll() async {
    if (_disposed || _stopped) return;
    final next = await refresh();
    if (_disposed || _stopped) return;
    if (next == _last) return;
    _last = next;
    _onChange?.call(next);
  }
}
