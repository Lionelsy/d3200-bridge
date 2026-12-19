import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../platform/asr_config.dart';

/// Persistence for the ASR client configuration (default off).
///
/// Kept out of [AppSettings]: R1b freezes that class at exactly five fields and
/// `app_settings.json` sanitizes unknown keys on startup. This file therefore
/// owns `{enabled, baseUrl, apiKeyRef, model, language, mode, protocol,
/// chunkSeconds, timeoutMs}` and **never contains the API key** — the key lives
/// in the Keychain or process memory, referenced only by
/// [AsrSettings.apiKeyRef].
///
/// Same fail-closed semantics as [AppSettingsStore]: only an explicit
/// `"enabled": true` turns the feature on; a missing, unreadable, corrupt or
/// non-regular file yields defaults and the corrupt bytes are never rewritten.
class AsrSettingsStore {
  AsrSettingsStore._();

  static const _fileName = 'asr_settings.json';
  static Future<void> _pendingSave = Future<void>.value();

  /// The settings file [loadSettings] and [saveSettings] share.
  ///
  /// [debugFileOverride] is honored by both: a save that ignored the override
  /// would write the real documents file while the load read the override, so
  /// a test (or a future isolated profile) would read stale settings back.
  static Future<File> _file() async {
    final override = debugFileOverride;
    if (override != null) return override;
    return AppPaths.documentsFile(_fileName);
  }

  /// Test seam: isolates a test process from the real settings file.
  @visibleForTesting
  static File? debugFileOverride;

  /// Test seam: resolves once every queued save has settled.
  @visibleForTesting
  static Future<void> debugDrainPendingWrites() => _pendingSave;

  /// Backwards-compatible boolean view used by the controller's startup gate.
  static Future<bool> load() async => (await loadSettings()).enabled;

  /// Loads the full configuration. Malformed JSON or wrong field types fall
  /// back to documented defaults; the original bytes stay on disk for
  /// diagnosis and are never rewritten here.
  static Future<AsrSettings> loadSettings() async {
    final File file;
    try {
      final override = debugFileOverride;
      file = override ?? await AppPaths.documentsFile(_fileName);
    } catch (_) {
      return const AsrSettings();
    }
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return const AsrSettings();
      final decoded = jsonDecode(await file.readAsString());
      return AsrSettings.fromJson(decoded);
    } catch (_) {
      return const AsrSettings();
    }
  }

  /// Backwards-compatible boolean save that preserves the rest of the config.
  static Future<void> save(bool enabled) async {
    final current = await loadSettings();
    await saveSettings(current.copyWith(enabled: enabled));
  }

  /// Atomic save. The map is built from [AsrSettings.toJson], which has no
  /// field capable of carrying the API key.
  ///
  /// A failed write is rethrown so [AsrService.applySettings] can report
  /// `ok: false` instead of claiming success. The serial queue is still kept
  /// alive by [_pendingSave]'s `catchError`: one failure never blocks the next
  /// save attempt.
  static Future<void> saveSettings(AsrSettings settings) {
    final encoded = const JsonEncoder.withIndent('  ')
        .convert(settings.toJson());
    final operation = _pendingSave.then((_) async {
      try {
        final file = await _file();
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsString(encoded, flush: true);
        await temporary.rename(file.path);
      } catch (error) {
        debugPrint('[AsrSettings] save failed: $error');
        rethrow;
      }
    });
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }
}
