// In-app alert backend (Dart half).
//
// The sandboxed, ad-hoc signed app cannot use the system notification centre
// at all: macOS rejects the authorization request outright. Alerts are
// therefore in-app only — an unread badge and a "recent alerts" list in the
// menu-bar popover (native side), plus an optional system alert sound.
//
// This file owns the user-facing policy: the five alert kinds, the master and
// per-category switches, the copy defaults, the scalar truncation, the ten
// minute dedupe for one bridge failure reason, the background/slow-run gate
// for a finished transcription, and the alert-sound preference sync. The
// native side (`macos/Runner/Notifications/NotificationService.swift`) owns the
// counters, the recent list and the rate-limited sound.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../l10n/app_l10n.dart';
import '../state/app_settings_store.dart';

/// The five alert kinds. The member order is frozen: `name` is the wire string
/// the native side parses, so new kinds may only be appended at the end.
enum AppNotificationKind {
  recordingDisconnected,
  lowBattery,
  bridgeUnhealthy,
  transcriptionDone,
  inputGuardPaused,
}

/// One alert as it reaches a delivery backend.
@immutable
class AppNotification {
  const AppNotification({
    required this.kind,
    required this.title,
    required this.body,
  });

  final AppNotificationKind kind;
  final String title;
  final String body;
}

/// One alert that was successfully delivered, broadcast to in-window surfaces.
///
/// Carries the truncated alert copy and the instance clock reading taken when
/// delivery completed. Alerts that were gated, cancelled, deduplicated or not
/// presented never produce an event.
@immutable
class AppNotificationEvent {
  const AppNotificationEvent({
    required this.kind,
    required this.title,
    required this.body,
    required this.time,
  });

  final AppNotificationKind kind;
  final String title;
  final String body;
  final DateTime time;
}

/// Delivery backend. Never throws; `send` returns `false` when the alert was
/// consumed but not presented. [setSoundEnabled] defaults to a no-op so a
/// backend that only presents alerts keeps working.
abstract class SystemNotificationSink {
  Future<bool> send(AppNotification notification);

  Future<void> setSoundEnabled(bool enabled) async {}
}

/// `soundcore/notifications` adapter.
///
/// Wire contract (implemented by the macOS Runner):
/// - `send` → `{kind: String, title: String, body: String}` → `Bool`
///   (whether the alert was presented);
/// - `setSoundEnabled` → `{enabled: Bool}` → `Bool`.
///
/// Construction never touches a platform channel. A missing handler or any
/// failure is reported as "not presented" / silence, never as a fabricated
/// success.
class MethodChannelSystemNotificationSink implements SystemNotificationSink {
  const MethodChannelSystemNotificationSink({MethodChannel? channel})
    : this._(channel);

  const MethodChannelSystemNotificationSink._(this._channel);

  static const String channelName = 'soundcore/notifications';
  static const String sendMethod = 'send';
  static const String setSoundEnabledMethod = 'setSoundEnabled';

  final MethodChannel? _channel;

  // The channel is resolved per call so construction stays side-effect free.
  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  Future<bool> send(AppNotification notification) async {
    if (!Platform.isMacOS) return false;
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        sendMethod,
        <String, Object?>{
          'kind': notification.kind.name,
          'title': notification.title,
          'body': notification.body,
        },
      );
      return reply == true;
    } on MissingPluginException {
      return false;
    } catch (error) {
      // Only the failure is recorded; the copy may carry a file name or other
      // content that must not reach a log line.
      debugPrint('[Notifications] native sink unavailable');
      return false;
    }
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    if (!Platform.isMacOS) return;
    try {
      await _effectiveChannel.invokeMethod<Object?>(
        setSoundEnabledMethod,
        <String, Object?>{'enabled': enabled},
      );
    } catch (error) {
      // A failed sound sync is never retried and never blocks an alert.
      debugPrint('[Notifications] native sound sync unavailable');
    }
  }
}

/// Alert policy plus the singleton the app talks to.
///
/// Every call re-reads the settings, so a switch the user just flipped applies
/// to the next alert without a restart. `notify` never throws: a failing sink,
/// a failing settings read and a missing native handler all degrade to "no
/// alert", and only the kind is ever logged.
class SystemNotifications {
  SystemNotifications._production()
    : _ownSink = const MethodChannelSystemNotificationSink(),
      _resolver = null,
      _readFromStore = true,
      _clock = DateTime.now;

  /// Test instance with every seam injected.
  ///
  /// A `null` [settings] resolver means the documented defaults are used: the
  /// instance never reads the settings file, so a test cannot depend on (or
  /// disturb) the developer's own settings.
  @visibleForTesting
  SystemNotifications.test({
    SystemNotificationSink? sink,
    AppSettings Function()? settings,
    DateTime Function()? now,
  }) : _ownSink = sink ?? const MethodChannelSystemNotificationSink(),
       _resolver = settings,
       _readFromStore = false,
       _clock = now ?? DateTime.now;

  /// How long one bridge failure reason stays quiet.
  static const Duration bridgeUnhealthyWindow = Duration(minutes: 10);

  /// Scalar limits shared with the native side.
  static const int maximumTitleScalars = 120;
  static const int maximumBodyScalars = 500;

  /// Default copy for [kind] in the active locale, resolved at notify time.
  ///
  /// [AppNotificationKind.inputGuardPaused] has no default copy: the caller
  /// supplies both halves.
  static ({String title, String body})? _defaultCopy(
    AppNotificationKind kind,
    AppLocalizations l,
  ) => switch (kind) {
    AppNotificationKind.recordingDisconnected => (
      title: l.noticeRecordingDisconnectedTitle,
      body: l.noticeRecordingDisconnectedBody,
    ),
    AppNotificationKind.lowBattery => (
      title: l.noticeLowBatteryTitle,
      body: l.noticeLowBatteryBody,
    ),
    AppNotificationKind.bridgeUnhealthy => (
      title: l.noticeBridgeUnhealthyTitle,
      body: l.noticeBridgeUnhealthyBody,
    ),
    AppNotificationKind.transcriptionDone => (
      title: l.noticeTranscriptionDoneTitle,
      body: l.noticeTranscriptionDoneBody,
    ),
    AppNotificationKind.inputGuardPaused => null,
  };

  final SystemNotificationSink _ownSink;
  final AppSettings Function()? _resolver;
  final bool _readFromStore;
  final DateTime Function() _clock;

  AppSettings _cached = const AppSettings();
  bool _loaded = false;

  /// Last value pushed to the current sink. Tracked per sink identity so a
  /// swapped backend receives the preference once before its first alert.
  SystemNotificationSink? _soundSyncedSink;
  bool? _soundSyncedValue;

  /// Timestamp of the last alert per bridge failure reason, keyed by
  /// `reason ?? ''`. Pruned on write so it cannot grow without bound.
  final Map<String, DateTime> _bridgeUnhealthyAt = <String, DateTime>{};

  /// Read-only broadcast of alerts that were actually delivered. A broadcast
  /// stream keeps no backlog: listeners only see alerts delivered while they
  /// are subscribed.
  final StreamController<AppNotificationEvent> _events =
      StreamController<AppNotificationEvent>.broadcast();

  /// Delivered alerts for in-window presentation. Never closes; a listener
  /// drives its own narrow rebuilds from this stream.
  Stream<AppNotificationEvent> get events => _events.stream;

  static SystemNotifications? _instanceOverride;
  static SystemNotifications? _productionInstance;
  static SystemNotificationSink? _sinkOverride;

  /// The process-wide instance.
  ///
  /// While [debugOverrideInstance] is installed it is returned instead, so a
  /// test can verify wiring without constructing (or reading the settings of)
  /// the production instance.
  static SystemNotifications get instance {
    final override = _instanceOverride;
    if (override != null) return override;
    return _productionInstance ??= SystemNotifications._production();
  }

  /// The settings the synchronous getters read.
  ///
  /// An injected resolver is consulted on every call, so a switch the caller
  /// just flipped is visible before the next `notify`; without one the last
  /// snapshot from `ensureLoaded`/`notify` is used.
  AppSettings get _effectiveSettings {
    final resolver = _resolver;
    if (resolver == null) return _cached;
    try {
      return resolver();
    } catch (error) {
      return const AppSettings();
    }
  }

  /// User master switch. Defaults to on until the first settings read lands.
  bool get enabled => _effectiveSettings.systemNotificationsEnabled;

  /// The master switch and the switch for one kind. Never use [enabled] in
  /// place of this when a category switch exists.
  bool enabledFor(AppNotificationKind kind) {
    final settings = _effectiveSettings;
    return settings.systemNotificationsEnabled &&
        _categoryEnabled(kind, settings);
  }

  /// Loads the settings once (preheat). Never throws; a test instance resolves
  /// immediately.
  Future<void> ensureLoaded() async {
    _cached = await _readSettings();
    _loaded = true;
  }

  /// Whether the settings were read at least once.
  @visibleForTesting
  bool get settingsLoaded => _loaded;

  /// Delivers one alert after applying the switches, the per-kind gate, the
  /// default copy and the scalar limits. Never throws.
  ///
  /// When [isCancelled] is provided it is checked after each awaited step and
  /// before the dedupe timestamp or sink delivery; a cancelled alert returns
  /// without presenting anything or consuming the dedupe window.
  Future<void> notify(
    AppNotificationKind kind, {
    String? title,
    String? body,
    String? reason,
    bool background = false,
    Duration? elapsed,
    bool Function()? isCancelled,
  }) async {
    try {
      final settings = await _readSettings();
      _cached = settings;
      _loaded = true;
      if (isCancelled?.call() == true) return;

      // The master switch also means "stay silent": no alert and no sound
      // preference pushed, so a muted user never hears a stray click.
      if (!settings.systemNotificationsEnabled) return;

      final sink = _sinkOverride ?? _ownSink;
      await _syncSound(sink, settings.alertSoundEnabled);
      if (isCancelled?.call() == true) return;

      if (!_categoryEnabled(kind, settings)) return;
      if (!_passesKindGate(kind, reason: reason, background: background, elapsed: elapsed)) {
        return;
      }

      final callerTitle = title;
      final callerBody = body;
      if (kind == AppNotificationKind.inputGuardPaused) {
        // This kind has no default copy: the caller must supply both halves.
        if (callerTitle == null ||
            callerTitle.trim().isEmpty ||
            callerBody == null ||
            callerBody.trim().isEmpty) {
          debugPrint('[Notifications] inputGuardPaused needs title and body');
          return;
        }
      }

      final copy = _defaultCopy(kind, AppL10n.current);
      final effectiveTitle =
          (callerTitle != null && callerTitle.trim().isNotEmpty)
          ? callerTitle
          : (copy?.title ?? '');
      final effectiveBody = (callerBody != null && callerBody.trim().isNotEmpty)
          ? callerBody
          : (copy?.body ?? '');

      // The dedupe key is written before the send is awaited: two calls for one
      // reason in the same turn must still deliver once, and a failed send
      // still counts as consumed.
      if (isCancelled?.call() == true) return;
      if (kind == AppNotificationKind.bridgeUnhealthy) {
        _rememberBridgeReason(reason ?? '');
      }

      final notification = AppNotification(
        kind: kind,
        title: _truncate(effectiveTitle, maximumTitleScalars),
        body: _truncate(effectiveBody, maximumBodyScalars),
      );

      bool delivered;
      try {
        delivered = await sink.send(notification);
      } catch (error) {
        delivered = false;
      }
      if (!delivered) {
        // Only the kind: the copy may carry a file name or other content.
        debugPrint('[Notifications] ${kind.name} not delivered');
      } else {
        try {
          _events.add(
            AppNotificationEvent(
              kind: notification.kind,
              title: notification.title,
              body: notification.body,
              time: _clock(),
            ),
          );
        } catch (_) {
          // Emission is best effort and must never change notify's outcome.
        }
      }
    } catch (error) {
      // `notify` must never throw into a recorder or a bridge observer.
      debugPrint('[Notifications] ${kind.name} failed');
    }
  }

  /// Test seam: replaces the sink of the production instance. The new backend
  /// receives the alert-sound preference before its first alert.
  @visibleForTesting
  static void overrideSink(SystemNotificationSink? sink) {
    _sinkOverride = sink;
  }

  /// Test seam: installs a replacement instance (or clears it). While installed
  /// [instance] neither constructs nor touches the production instance.
  @visibleForTesting
  static void debugOverrideInstance(SystemNotifications? instance) {
    _instanceOverride = instance;
  }

  Future<AppSettings> _readSettings() async {
    final resolver = _resolver;
    if (resolver != null) {
      try {
        return resolver();
      } catch (error) {
        debugPrint('[Notifications] settings read failed');
        return const AppSettings();
      }
    }
    if (!_readFromStore) return const AppSettings();
    try {
      return await AppSettingsStore.load();
    } catch (error) {
      debugPrint('[Notifications] settings read failed');
      return const AppSettings();
    }
  }

  Future<void> _syncSound(SystemNotificationSink sink, bool enabled) async {
    if (identical(_soundSyncedSink, sink) && _soundSyncedValue == enabled) {
      return;
    }
    // Recorded before the await: a failing push is not retried (the next change
    // or a new sink tries again).
    _soundSyncedSink = sink;
    _soundSyncedValue = enabled;
    try {
      await sink.setSoundEnabled(enabled);
    } catch (error) {
      // Never blocks the alert, never surfaces the error to the caller.
    }
  }

  bool _categoryEnabled(AppNotificationKind kind, AppSettings settings) {
    switch (kind) {
      case AppNotificationKind.recordingDisconnected:
        return settings.notifyRecordingDisconnected;
      case AppNotificationKind.lowBattery:
        return settings.notifyLowBattery;
      case AppNotificationKind.bridgeUnhealthy:
        return settings.notifyBridgeUnhealthy;
      case AppNotificationKind.transcriptionDone:
        return settings.notifyTranscriptionDone;
      case AppNotificationKind.inputGuardPaused:
        return settings.notifyInputGuardPaused;
    }
  }

  /// Per-kind gate that runs after the switches. A blocked alert never writes
  /// the dedupe key.
  bool _passesKindGate(
    AppNotificationKind kind, {
    required String? reason,
    required bool background,
    required Duration? elapsed,
  }) {
    switch (kind) {
      case AppNotificationKind.bridgeUnhealthy:
        final last = _bridgeUnhealthyAt[reason ?? ''];
        if (last == null) return true;
        return _clock().difference(last) >= bridgeUnhealthyWindow;
      case AppNotificationKind.transcriptionDone:
        // Both halves are required: a foreground run and a run that finished
        // within thirty seconds are not worth an alert.
        if (!background) return false;
        if (elapsed == null) return false;
        return elapsed > const Duration(seconds: 30);
      case AppNotificationKind.recordingDisconnected:
      case AppNotificationKind.lowBattery:
      case AppNotificationKind.inputGuardPaused:
        return true;
    }
  }

  void _rememberBridgeReason(String key) {
    final now = _clock();
    _bridgeUnhealthyAt.removeWhere(
      (String _, DateTime at) => now.difference(at) >= bridgeUnhealthyWindow,
    );
    _bridgeUnhealthyAt[key] = now;
  }

  /// Unicode-scalar truncation, matching the native side. A cut never leaves a
  /// lone surrogate or half a grapheme inside the kept prefix because scalars
  /// are the unit, not code units.
  static String _truncate(String value, int limit) {
    final runes = value.runes;
    if (runes.length <= limit) return value;
    return String.fromCharCodes(runes.take(limit));
  }
}
