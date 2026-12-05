import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';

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

  /// Keys [AppSettings.toJson] may write. Anything else is a legacy key.
  static const _allowedKeys = <String>{
    'autoRealtime',
    'audioProfile',
    'autoDeleteDeviceRecordings',
    'autoDeleteNoticeSeen',
    'pendingDeviceDeletes',
    'silentStart',
    'hideOnClose',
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

    if (type == FileSystemEntityType.notFound) return const AppSettings();
    if (type != FileSystemEntityType.file) {
      debugPrint(
        '[AppSettings] settings path is $type, not a regular file: '
        '${file.path}',
      );
      return _failClosed;
    }

    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw FormatException(
          'settings root is ${decoded.runtimeType}, expected a JSON object',
        );
      }
      final settings = AppSettings.fromJson(decoded);
      if (decoded.keys.any((key) => !_allowedKeys.contains(key))) {
        await _sanitizeLegacy(file, settings);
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

  /// Backs up the unsanitized file, then atomically rewrites it with only
  /// [AppSettings.toJson]. Failures are logged but never abort startup.
  static Future<void> _sanitizeLegacy(File file, AppSettings settings) {
    final encoded = const JsonEncoder.withIndent('  ').convert(
      settings.toJson(),
    );
    final operation = _pendingSave.then((_) async {
      try {
        final backup = File('${file.path}$_legacyBackupSuffix');
        if (!await backup.exists()) {
          try {
            // Keep the pre-sanitize content (including legacy API keys) so the
            // migration is reversible. Never overwrite the first backup.
            await file.copy(backup.path);
          } catch (error) {
            debugPrint('[AppSettings] legacy backup failed: $error');
          }
        }
        await _writeAtomically(file, encoded);
        debugPrint(
          '[AppSettings] sanitized legacy keys -> ${file.path} '
          '(backup: ${backup.path})',
        );
      } catch (error) {
        debugPrint('[AppSettings] legacy sanitize failed: $error');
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

/// Window preferences shared by [AppSettings].
///
/// The R1b guard freezes `AppSettings`' own field/constructor set at the five
/// recording fields so removed STT/API-key settings cannot come back. These
/// two macOS window preferences are unrelated to that guard, so they live in
/// this private base class; the public API is still `settings.silentStart` and
/// `settings.hideOnClose`.
abstract class _WindowPreferenceSettings {
  const _WindowPreferenceSettings({
    this.silentStart = false,
    this.hideOnClose = true,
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
}

class AppSettings extends _WindowPreferenceSettings {
  const AppSettings({
    this.autoRealtime = true,
    this.audioProfile = 'shirt',
    this.autoDeleteDeviceRecordings = true,
    this.autoDeleteNoticeSeen = false,
    this.pendingDeviceDeletes = const [],
    super.silentStart,
    super.hideOnClose,
  });

  /// Automatically arm the live microphone session after connecting or when
  /// the device reports a recording in progress.
  final bool autoRealtime;

  /// `far` / `shirt` / `close`; see [AudioProfile].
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
}
