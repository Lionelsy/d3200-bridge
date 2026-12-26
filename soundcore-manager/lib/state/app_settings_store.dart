import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../l10n/app_l10n.dart';
import '../platform/app_paths.dart';

/// How the export joins the device hotspot. Default is [auto] and is never
/// persisted; only an explicit [manual] choice is written.
enum WifiJoinMode {
  auto,
  manual;

  static WifiJoinMode parse(Object? raw) =>
      raw == 'manual' ? WifiJoinMode.manual : WifiJoinMode.auto;
}

/// Persisted appearance preference. [persistedName] is the ASCII JSON value;
/// the default [system] is never written and unknown values fall back to it.
enum AppThemeMode {
  system('system'),
  light('light'),
  dark('dark');

  const AppThemeMode(this.persistedName);

  final String persistedName;

  static AppThemeMode parse(Object? raw) {
    for (final value in values) {
      if (value.persistedName == raw) return value;
    }
    return AppThemeMode.system;
  }
}

/// Lightweight JSON settings for recording preferences.
///
/// Transcription settings were removed. Legacy keys (including plaintext API
/// keys) are dropped on load: the original file is copied to
/// `app_settings.json.legacy.bak` first, then rewritten atomically with only
/// the keys below. This makes the startup path itself remove old credentials
/// instead of waiting for the user to open the settings screen.
///
/// A file that exists but cannot be trusted (unparsable, unreadable, or not a
/// regular file) is never rewritten: its bytes are copied to
/// `app_settings.json.corrupt.bak` (best effort) and loading fails closed with
/// automatic device deletion disabled.
class AppSettingsStore {
  AppSettingsStore._();

  static const _fileName = 'app_settings.json';
  static const _legacyBackupSuffix = '.legacy.bak';
  static const _corruptBackupSuffix = '.corrupt.bak';
  static const int _enoent = 2;

  /// True only when opening [file] fails with POSIX ENOENT (2).
  ///
  /// `FileSystemEntity.type` collapses permission errors (such as EACCES on a
  /// parent directory) into `notFound`; opening distinguishes a genuinely
  /// missing file from an unreadable path so fail-closed loading stays armed.
  static Future<bool> _confirmedMissing(File file) async {
    try {
      final handle = await file.open();
      await handle.close();
      return false;
    } on FileSystemException catch (error) {
      return error.osError?.errorCode == _enoent;
    } catch (_) {
      return false;
    }
  }

  /// Keys [AppSettings.toJson] may write. Anything else is a legacy key.
  static const _allowedKeys = <String>{
    'autoRealtime',
    'audioProfile',
    'autoDeleteDeviceRecordings',
    'autoDeleteNoticeSeen',
    'pendingDeviceDeletes',
    'silentStart',
    'hideOnClose',
    'autoGenerateWav',
    // Alert and input-guard preferences.
    'systemNotificationsEnabled',
    'notifyRecordingDisconnected',
    'notifyLowBattery',
    'notifyBridgeUnhealthy',
    'notifyTranscriptionDone',
    'notifyInputGuardPaused',
    'alertSoundEnabled',
    'autoRestoreDefaultInput',
    'monitorSleepWhenIdle',
    'wifiJoinMode',
    'listPaneWidth',
    // UI language preference (`system` / `zh` / `en`).
    'appLocale',
    // Appearance preference (`system` / `light` / `dark`).
    'appThemeMode',
  };

  static Future<void> _pendingSave = Future.value();

  /// Test seam: isolates a test process from the developer's real settings
  /// file. Null in production.
  @visibleForTesting
  static File? debugFileOverride;

  static Future<File> _file() async {
    final override = debugFileOverride;
    if (override != null) return override;
    return AppPaths.documentsFile(_fileName);
  }

  /// Test seam: resolves once every queued save has settled, so a test can
  /// delete its per-file root without a late write recreating it.
  @visibleForTesting
  static Future<void> debugDrainPendingWrites() => _pendingSave;

  /// Settings returned when a file exists but cannot be trusted.
  ///
  /// [AppSettings.autoDeleteDeviceRecordings] is a destructive default, so a
  /// damaged/unreadable settings file must never re-arm it. Only a genuinely
  /// missing file may fall back to [AppSettings].
  static const _failClosed = AppSettings(
    autoDeleteDeviceRecordings: false,
    autoDeleteNoticeSeen: false,
    wifiJoinMode: WifiJoinMode.manual,
  );

  /// Loads the persisted settings.
  ///
  /// Contract: only a genuinely missing file returns the documented defaults.
  /// Anything else that cannot be read or parsed returns [_failClosed]
  /// (`autoDeleteDeviceRecordings: false`) and leaves the original bytes alone.
  static Future<AppSettings> load() async {
    final File file;
    try {
      file = await _file();
    } catch (e) {
      debugPrint('[AppSettings] cannot resolve settings path: $e');
      return _failClosed;
    }

    FileSystemEntityType type;
    try {
      // A directory (or any other non-regular entry) at the settings path makes
      // `File.exists()` false, which used to look like "no settings file".
      type = await FileSystemEntity.type(file.path, followLinks: false);
    } catch (e) {
      debugPrint('[AppSettings] cannot stat ${file.path}: $e');
      return _failClosed;
    }

    if (type == FileSystemEntityType.notFound) {
      if (await _confirmedMissing(file)) return const AppSettings();
      debugPrint(
        '[AppSettings] settings path could not be confirmed missing: '
        '${file.path}',
      );
      return _failClosed;
    }
    if (type != FileSystemEntityType.file) {
      debugPrint(
        '[AppSettings] settings path is $type, not a regular file: '
        '${file.path}',
      );
      return _failClosed;
    }

    try {
      final bytes = await file.readAsBytes();
      final raw = utf8.decode(bytes);
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw FormatException(
          'settings root is ${decoded.runtimeType}, expected a JSON object',
        );
      }
      final settings = AppSettings.fromJson(decoded);
      if (decoded.keys.any((key) => !_allowedKeys.contains(key))) {
        await _sanitizeLegacy(file);
      }
      return settings;
    } catch (e) {
      debugPrint('[AppSettings] load failed (${file.path}): $e');
      // Keep the damaged bytes for diagnosis, but never rewrite the original:
      // a failed load must not destroy evidence or re-run the legacy migration.
      await _backupCorrupt(file);
      return _failClosed;
    }
  }

  /// Best-effort copy of a settings file that exists but cannot be trusted.
  /// Never throws and never touches the original file.
  static Future<void> _backupCorrupt(File file) async {
    try {
      // `File.exists()` is false for a directory, so this also guards the
      // non-regular cases stat'ed above.
      if (!await file.exists()) return;
      final backup = File('${file.path}$_corruptBackupSuffix');
      await file.copy(backup.path);
      debugPrint('[AppSettings] kept damaged settings at ${backup.path}');
    } catch (error) {
      debugPrint('[AppSettings] corrupt settings backup failed: $error');
    }
  }

  /// Best-effort copy of a settings file that still carries unknown (legacy)
  /// keys, before it is rewritten. Never overwrites the first backup and never
  /// touches the original file.
  static Future<void> _backupLegacy(File file) async {
    final backup = File('${file.path}$_legacyBackupSuffix');
    try {
      if (await backup.exists()) return;
      // Keep the pre-sanitize content (including legacy API keys) so the
      // migration is reversible.
      await file.copy(backup.path);
    } catch (error) {
      debugPrint('[AppSettings] legacy backup failed: $error');
    }
  }

  /// Backs up the unsanitized file, then atomically rewrites it with only
  /// [AppSettings.toJson]. Failures are logged but never abort startup.
  ///
  /// The rewritten payload is produced from the file *inside the queue*: a
  /// preference write may have landed since the caller read the file, and
  /// replaying a pre-read snapshot would silently drop it. A failed re-read or
  /// a file that no longer carries unknown keys writes nothing — this pass
  /// never recreates a file.
  static Future<void> _sanitizeLegacy(File file) {
    final operation = _pendingSave.then((_) async {
      try {
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type != FileSystemEntityType.file) {
          debugPrint(
            '[AppSettings] legacy sanitize skipped: settings path is $type',
          );
          return;
        }
        final bytes = await file.readAsBytes();
        final raw = utf8.decode(bytes);
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) {
          throw FormatException(
            'settings root is ${decoded.runtimeType}, expected a JSON object',
          );
        }
        if (!decoded.keys.any((key) => !_allowedKeys.contains(key))) return;
        await _backupLegacy(file);
        final backup = File('${file.path}$_legacyBackupSuffix');
        final encoded = const JsonEncoder.withIndent('  ').convert(
          AppSettings.fromJson(decoded).toJson(),
        );
        await _writeAtomically(file, encoded);
        debugPrint(
          '[AppSettings] sanitized legacy keys -> ${file.path} '
          '(backup: ${backup.path})',
        );
      } catch (error) {
        debugPrint('[AppSettings] legacy sanitize skipped: $error');
      }
    });
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  static Future<void> save(AppSettings s, {bool strict = false}) {
    final encoded = const JsonEncoder.withIndent('  ').convert(s.toJson());
    final operation = _pendingSave.then((_) async {
      try {
        await _writeAtomically(await _file(), encoded);
      } catch (error) {
        debugPrint('[AppSettings] save failed: $error');
        if (strict) rethrow;
      }
    });
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  /// Reads the newest persisted snapshot, applies [mutate] and writes it back.
  ///
  /// The only write path for a caller that changes some keys: `load()` +
  /// `copyWith()` + `save()` would replay a stale snapshot over the keys
  /// another writer just stored. Serialized on the same queue as [save], so a
  /// preference write that lands during startup cannot be lost, and the legacy
  /// cleanup pass reads the file again instead of replaying an old copy.
  ///
  /// A missing file starts from the documented defaults; a damaged one is
  /// copied to `.corrupt.bak` first and starts from the fail-closed baseline
  /// (automatic device deletion off, everything else at its default). A path
  /// that is not a regular file, a failed write, or a throwing [mutate] writes
  /// nothing; with [strict] the error is rethrown to the caller, otherwise it
  /// is only logged.
  static Future<void> update(
    AppSettings Function(AppSettings current) mutate, {
    bool strict = false,
  }) {
    final operation = _pendingSave.then(
      (_) => _runUpdate(mutate, strict: strict),
    );
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  static Future<void> _runUpdate(
    AppSettings Function(AppSettings current) mutate, {
    required bool strict,
  }) async {
    final File file;
    try {
      file = await _file();
    } catch (error) {
      debugPrint('[AppSettings] cannot resolve settings path: $error');
      if (strict) rethrow;
      return;
    }

    final AppSettings current;
    try {
      final read = await _readForUpdate(file);
      if (!read.writable) {
        final failure = FileSystemException(
          'settings path is not a regular file',
          file.path,
        );
        debugPrint('[AppSettings] update skipped: ${failure.message}');
        if (strict) throw failure;
        return;
      }
      current = read.settings;
    } catch (error) {
      // Only reachable when even the stat/backup failed: nothing was written.
      debugPrint('[AppSettings] update read failed (${file.path}): $error');
      if (strict) rethrow;
      return;
    }

    final AppSettings updated;
    try {
      updated = mutate(current);
    } catch (error) {
      // A throwing mutation writes nothing. Strict callers see the error; the
      // queue itself must survive, so a non-strict call only logs it.
      debugPrint('[AppSettings] update mutate failed: $error');
      if (strict) rethrow;
      return;
    }
    final encoded = const JsonEncoder.withIndent('  ').convert(updated.toJson());
    try {
      await _writeAtomically(file, encoded);
    } catch (error) {
      debugPrint('[AppSettings] update failed: $error');
      if (strict) rethrow;
    }
  }

  /// Reads the baseline for [update] without calling [load] (which would
  /// enqueue another write on the same queue and wait for itself).
  static Future<({AppSettings settings, bool writable})> _readForUpdate(
    File file,
  ) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      if (await _confirmedMissing(file)) {
        return (settings: const AppSettings(), writable: true);
      }
      return (settings: _failClosed, writable: false);
    }
    if (type != FileSystemEntityType.file) {
      return (settings: _failClosed, writable: false);
    }
    try {
      final bytes = await file.readAsBytes();
      final raw = utf8.decode(bytes);
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw FormatException(
          'settings root is ${decoded.runtimeType}, expected a JSON object',
        );
      }
      if (decoded.keys.any((key) => !_allowedKeys.contains(key))) {
        await _backupLegacy(file);
      }
      return (settings: AppSettings.fromJson(decoded), writable: true);
    } on FormatException catch (error) {
      debugPrint('[AppSettings] update found damaged settings: $error');
      // Keep the damaged bytes for diagnosis; the baseline must not re-arm
      // destructive defaults.
      await _backupCorrupt(file);
      return (settings: _failClosed, writable: true);
    }
  }

  static Future<void> _writeAtomically(File file, String encoded) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(encoded, flush: true);
    await temporary.rename(file.path);
  }
}

/// Result of a controller preference setter that had to persist before it
/// could be reported as applied.
@immutable
class SettingsApplyResult {
  const SettingsApplyResult({required this.ok, required this.message});

  const SettingsApplyResult.success([this.message = '已保存']) : ok = true;

  const SettingsApplyResult.failure(this.message) : ok = false;

  final bool ok;

  /// User-facing message; shown only on failure by the settings page.
  final String message;
}

/// Local preferences shared by [AppSettings] that are unrelated to the
/// recording dataset: the macOS window, alert, input-guard and layout
/// preferences.
///
/// The settings guard freezes `AppSettings`' own field/constructor set at the
/// five recording fields so removed STT/API-key settings cannot come back.
/// These preferences are unrelated to that guard, so they live in this private
/// base class; the public API is still `settings.<key>` /
/// `AppSettings.copyWith`.
abstract class _PreferenceSettings {
  const _PreferenceSettings({
    this.silentStart = false,
    this.hideOnClose = true,
    this.autoGenerateWav = false,
    this.systemNotificationsEnabled = true,
    this.notifyRecordingDisconnected = true,
    this.notifyLowBattery = true,
    this.notifyBridgeUnhealthy = true,
    this.notifyTranscriptionDone = true,
    this.notifyInputGuardPaused = true,
    this.alertSoundEnabled = true,
    this.autoRestoreDefaultInput = false,
    this.monitorSleepWhenIdle = true,
    this.wifiJoinMode = WifiJoinMode.auto,
    this.listPaneWidth,
    this.appLocale = AppLocale.system,
    this.appThemeMode = AppThemeMode.system,
  });

  /// Start with only the menu-bar icon instead of opening the main window.
  ///
  /// This is a user intent consumed by the native window; whether the window
  /// is actually visible is decided by the native startup path (see
  /// `window_preferences_service.dart`).
  final bool silentStart;

  /// Closing the main window hides it to the menu bar. When false, the close
  /// button terminates the app through the normal shutdown coordinator.
  ///
  /// Defaults to true so an upgraded user keeps the existing behaviour.
  final bool hideOnClose;

  /// Whether every finished recording additionally gets a derived WAV copy.
  ///
  /// Off by default: the local library keeps the compressed `.opus`.
  /// Playback/share mux `.ogg` on demand, and the recording detail page can
  /// export a WAV explicitly (that action ignores this flag). Turning it on
  /// only affects recordings finalized after the change; history is never
  /// back-filled.
  final bool autoGenerateWav;

  /// Master switch for in-app alerts. On by default; a damaged settings file
  /// must not silently mute them.
  final bool systemNotificationsEnabled;

  /// Per-category switches. On by default, so an upgrade keeps alerting until
  /// the user turns a category off.
  final bool notifyRecordingDisconnected;
  final bool notifyLowBattery;
  final bool notifyBridgeUnhealthy;
  final bool notifyTranscriptionDone;
  final bool notifyInputGuardPaused;

  /// Whether an alert also plays the built-in system sound. On by default.
  final bool alertSoundEnabled;

  /// Let the input guard switch the system default input back to the virtual
  /// microphone on its own when another device takes it over. Opt-in; when the
  /// default input keeps being taken back the guard pauses itself for a while
  /// and raises an alert instead of fighting over it.
  final bool autoRestoreDefaultInput;

  /// Let the bridge's readback monitor sleep while no audio is flowing, so the
  /// microphone-in-use indicator goes off between recordings. On by default:
  /// the helper is started with `--monitor-idle-sleep` unless the user turns
  /// this off, and it wakes as soon as audio arrives again. Applies the next
  /// time the helper starts.
  final bool monitorSleepWhenIdle;

  /// How the export joins the device hotspot. Default auto (not persisted).
  final WifiJoinMode wifiJoinMode;

  /// Width of the library pane in points; `null` means "use the default".
  /// Only a finite positive number is ever persisted.
  final double? listPaneWidth;

  /// UI language preference: `system` (follow macOS), `zh` or `en`.
  final AppLocale appLocale;

  /// Appearance preference: `system` (follow macOS), `light` or `dark`.
  final AppThemeMode appThemeMode;
}

/// Sentinel for [AppSettings.copyWith]: distinguishes "keep the current pane
/// width" from "clear it" (`listPaneWidth: null`).
const Object _listPaneWidthUnset = Object();

class AppSettings extends _PreferenceSettings {
  const AppSettings({
    this.autoRealtime = true,
    this.audioProfile = 'shirt',
    this.autoDeleteDeviceRecordings = true,
    this.autoDeleteNoticeSeen = false,
    this.pendingDeviceDeletes = const [],
    super.silentStart,
    super.hideOnClose,
    super.autoGenerateWav,
    super.systemNotificationsEnabled,
    super.notifyRecordingDisconnected,
    super.notifyLowBattery,
    super.notifyBridgeUnhealthy,
    super.notifyTranscriptionDone,
    super.notifyInputGuardPaused,
    super.alertSoundEnabled,
    super.autoRestoreDefaultInput,
    super.monitorSleepWhenIdle,
    super.wifiJoinMode,
    super.listPaneWidth,
    super.appLocale,
    super.appThemeMode,
  });

  /// Automatically arm the live microphone session after connecting or when
  /// the device reports a recording in progress.
  final bool autoRealtime;

  /// `far` / `shirt` / `close` / `off`; see [AudioProfile].
  final String audioProfile;

  /// Delete the device-side file after a live microphone session ends.
  /// The Mac-local copy is kept for playback/history.
  final bool autoDeleteDeviceRecordings;

  /// Whether the one-time disclosure for the existing auto-delete setting was
  /// dismissed. This is UI state only: it never feeds the delete policy.
  ///
  /// Missing/legacy values are `false` so an upgraded user sees the notice
  /// once; only a JSON `true` is accepted (see [AppSettings.fromJson]).
  final bool autoDeleteNoticeSeen;

  /// Device file ids whose auto-delete has not been acknowledged yet. They are
  /// retried on the next connection if the device was already gone.
  final List<int> pendingDeviceDeletes;

  AppSettings copyWith({
    bool? autoRealtime,
    String? audioProfile,
    bool? autoDeleteDeviceRecordings,
    bool? autoDeleteNoticeSeen,
    List<int>? pendingDeviceDeletes,
    bool? silentStart,
    bool? hideOnClose,
    bool? autoGenerateWav,
    bool? systemNotificationsEnabled,
    bool? notifyRecordingDisconnected,
    bool? notifyLowBattery,
    bool? notifyBridgeUnhealthy,
    bool? notifyTranscriptionDone,
    bool? notifyInputGuardPaused,
    bool? alertSoundEnabled,
    bool? autoRestoreDefaultInput,
    bool? monitorSleepWhenIdle,
    WifiJoinMode? wifiJoinMode,
    Object? listPaneWidth = _listPaneWidthUnset,
    AppLocale? appLocale,
    AppThemeMode? appThemeMode,
  }) {
    return AppSettings(
      autoRealtime: autoRealtime ?? this.autoRealtime,
      audioProfile: audioProfile ?? this.audioProfile,
      autoDeleteDeviceRecordings:
          autoDeleteDeviceRecordings ?? this.autoDeleteDeviceRecordings,
      autoDeleteNoticeSeen: autoDeleteNoticeSeen ?? this.autoDeleteNoticeSeen,
      pendingDeviceDeletes: pendingDeviceDeletes ?? this.pendingDeviceDeletes,
      silentStart: silentStart ?? this.silentStart,
      hideOnClose: hideOnClose ?? this.hideOnClose,
      autoGenerateWav: autoGenerateWav ?? this.autoGenerateWav,
      systemNotificationsEnabled:
          systemNotificationsEnabled ?? this.systemNotificationsEnabled,
      notifyRecordingDisconnected:
          notifyRecordingDisconnected ?? this.notifyRecordingDisconnected,
      notifyLowBattery: notifyLowBattery ?? this.notifyLowBattery,
      notifyBridgeUnhealthy:
          notifyBridgeUnhealthy ?? this.notifyBridgeUnhealthy,
      notifyTranscriptionDone:
          notifyTranscriptionDone ?? this.notifyTranscriptionDone,
      notifyInputGuardPaused:
          notifyInputGuardPaused ?? this.notifyInputGuardPaused,
      alertSoundEnabled: alertSoundEnabled ?? this.alertSoundEnabled,
      autoRestoreDefaultInput:
          autoRestoreDefaultInput ?? this.autoRestoreDefaultInput,
      monitorSleepWhenIdle: monitorSleepWhenIdle ?? this.monitorSleepWhenIdle,
      wifiJoinMode: wifiJoinMode ?? this.wifiJoinMode,
      listPaneWidth: identical(listPaneWidth, _listPaneWidthUnset)
          ? this.listPaneWidth
          : _positiveDouble(listPaneWidth),
      appLocale: appLocale ?? this.appLocale,
      appThemeMode: appThemeMode ?? this.appThemeMode,
    );
  }

  Map<String, dynamic> toJson() => {
    'autoRealtime': autoRealtime,
    'audioProfile': audioProfile,
    'autoDeleteDeviceRecordings': autoDeleteDeviceRecordings,
    // Omit the default `false` so an untouched file keeps its three-key shape
    // and the legacy-key detector never treats this key as missing/unknown.
    if (autoDeleteNoticeSeen) 'autoDeleteNoticeSeen': true,
    if (pendingDeviceDeletes.isNotEmpty)
      'pendingDeviceDeletes': pendingDeviceDeletes,
    // Only non-default window preferences are written: an untouched settings
    // file keeps exactly the three original keys.
    if (silentStart) 'silentStart': true,
    if (!hideOnClose) 'hideOnClose': false,
    // Off by default, so an untouched file keeps exactly the three original
    // keys and the legacy-key detector never sees a new key on upgrade.
    if (autoGenerateWav) 'autoGenerateWav': true,
    // Default-on switches are only written when turned off.
    if (!systemNotificationsEnabled) 'systemNotificationsEnabled': false,
    if (!notifyRecordingDisconnected) 'notifyRecordingDisconnected': false,
    if (!notifyLowBattery) 'notifyLowBattery': false,
    if (!notifyBridgeUnhealthy) 'notifyBridgeUnhealthy': false,
    if (!notifyTranscriptionDone) 'notifyTranscriptionDone': false,
    if (!notifyInputGuardPaused) 'notifyInputGuardPaused': false,
    if (!alertSoundEnabled) 'alertSoundEnabled': false,
    // Opt-in switches are only written when turned on.
    if (autoRestoreDefaultInput) 'autoRestoreDefaultInput': true,
    // Auto is the default and stays omitted; only manual is persisted.
    if (wifiJoinMode == WifiJoinMode.manual) 'wifiJoinMode': 'manual',
    // Readback sleep defaults on, so only an explicit opt-out is written.
    if (!monitorSleepWhenIdle) 'monitorSleepWhenIdle': false,
    // A hostile number is never persisted, even if it reached a field through
    // a direct constructor call.
    if (listPaneWidth != null &&
        listPaneWidth!.isFinite &&
        listPaneWidth! > 0)
      'listPaneWidth': listPaneWidth,
    // `system` is the default and stays omitted, so an untouched file keeps
    // its original three-key shape and the legacy-key detector never sees a
    // new key on upgrade.
    if (appLocale != AppLocale.system) 'appLocale': appLocale.persistedName,
    if (appThemeMode != AppThemeMode.system)
      'appThemeMode': appThemeMode.persistedName,
  };

  factory AppSettings.fromJson(Map<String, dynamic> map) {
    return AppSettings(
      autoRealtime: map['autoRealtime'] != false,
      audioProfile: _str(map['audioProfile']) ?? 'shirt',
      // A missing key keeps the default (enabled). Once the key exists only
      // the JSON boolean `true` may arm device deletion; a hand-edited or
      // partially corrupted value ("false", 0, 1, null, ...) disables it.
      autoDeleteDeviceRecordings:
          !map.containsKey('autoDeleteDeviceRecordings') ||
          map['autoDeleteDeviceRecordings'] == true,
      // Disclosure is fail-closed in the opposite direction: only a real JSON
      // `true` counts as "already seen". A missing key, "true", 1 or null all
      // keep the notice eligible to appear.
      autoDeleteNoticeSeen: map['autoDeleteNoticeSeen'] == true,
      pendingDeviceDeletes: _intList(map['pendingDeviceDeletes']),
      // Opt-in flags accept only a real JSON `true`; a corrupted value must
      // never turn the main window off at startup.
      silentStart: map['silentStart'] == true,
      // Closing to the menu bar is the safe default: a missing or corrupted
      // value keeps hiding instead of terminating the app unexpectedly.
      hideOnClose: map['hideOnClose'] != false,
      // Storage format is opt-in: only a real JSON `true` starts generating
      // derived WAVs; anything else keeps the compressed-only default.
      autoGenerateWav: map['autoGenerateWav'] == true,
      // Alert switches default on: only a real JSON `false` mutes them, so a
      // damaged or hand-edited value cannot silently turn alerts off.
      systemNotificationsEnabled: map['systemNotificationsEnabled'] != false,
      notifyRecordingDisconnected:
          map['notifyRecordingDisconnected'] != false,
      notifyLowBattery: map['notifyLowBattery'] != false,
      notifyBridgeUnhealthy: map['notifyBridgeUnhealthy'] != false,
      notifyTranscriptionDone: map['notifyTranscriptionDone'] != false,
      notifyInputGuardPaused: map['notifyInputGuardPaused'] != false,
      alertSoundEnabled: map['alertSoundEnabled'] != false,
      // Input-guard and Wi-Fi switches are opt-in: only a real JSON `true`
      // enables them.
      autoRestoreDefaultInput: map['autoRestoreDefaultInput'] == true,
      // Readback sleep defaults on: only a real JSON `false` turns it off, so
      // missing or damaged values keep the safer microphone-indicator behavior.
      monitorSleepWhenIdle: map['monitorSleepWhenIdle'] != false,
      wifiJoinMode: WifiJoinMode.parse(map['wifiJoinMode']),
      listPaneWidth: _positiveDouble(map['listPaneWidth']),
      appLocale: AppLocale.parse(map['appLocale']),
      appThemeMode: AppThemeMode.parse(map['appThemeMode']),
    );
  }

  static List<int> _intList(dynamic v) {
    if (v is! List) return const [];
    return v
        .whereType<num>()
        .map((e) => e.toInt())
        .where((e) => e > 0)
        .toSet()
        .toList();
  }

  static String? _str(dynamic v) {
    final s = '$v'.trim();
    if (s.isEmpty || s == 'null') return null;
    return s;
  }

  /// A pane width is only usable when it is a finite positive number; an int
  /// from JSON becomes a double.
  static double? _positiveDouble(dynamic v) {
    if (v is! num) return null;
    final value = v.toDouble();
    if (!value.isFinite || value <= 0) return null;
    return value;
  }
}
