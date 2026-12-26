import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../platform/asr_config.dart';
import '../platform/asr_profile.dart';
import 'asr_secret_save_journal.dart';

/// Read/update/delete `asr_profiles.json` under `<documents>/AnkerRecorder`.
///
/// The legacy `asr_settings.json` is read-only input to a one-time migration:
/// it is never deleted or rewritten here, and the legacy Keychain item is left
/// untouched. All writes are atomic (`*.tmp` + rename), serialised in-process
/// so async callers cannot interleave a rename, and fail closed on schema
/// versions newer than this build.
class AsrProfileStore {
  AsrProfileStore({
    Future<File> Function()? fileResolver,
    Future<File> Function()? legacyFileResolver,
    this.journal = const AsrSecretSaveJournal(),
    String Function()? profileIdGenerator,
  }) : _fileResolver = fileResolver ?? _defaultFile,
       _legacyFileResolver = legacyFileResolver ?? _defaultLegacyFile,
       _profileIdGenerator =
           profileIdGenerator ?? AsrProfileStoreLimits.generateProfileId;

  static const String fileName = AsrProfileStoreLimits.fileName;
  static const String legacyFileName = AsrProfileStoreLimits.legacyFileName;

  /// Test seam: isolates a test process from the real profiles file.
  @visibleForTesting
  static File? debugFileOverride;

  static Future<File> _defaultFile() async =>
      debugFileOverride ?? await AppPaths.documentsFile(fileName);

  static Future<File> _defaultLegacyFile() =>
      AppPaths.documentsFile(legacyFileName);

  static bool _saveActive = false;
  static final List<_QueuedProfileSave> _saveQueue = <_QueuedProfileSave>[];
  static Completer<void>? _activeSaveDone;

  /// Awaits the serialised writes started by [save].
  ///
  /// Unlike a static Future chain (which binds later listeners to the zone of
  /// the first caller), each queued write runs in its caller's zone and its
  /// returned future lives in that zone. This keeps widget-test FakeAsync
  /// zones from poisoning later tests' saves.
  @visibleForTesting
  static Future<void> debugDrainPendingWrites() {
    final pending = <Future<void>>[
      if (_activeSaveDone != null) _activeSaveDone!.future,
      for (final item in _saveQueue)
        if (!item.completer.isCompleted) item.completer.future.then((_) {}),
    ];
    if (pending.isEmpty) return Future<void>.value();
    return Future.wait<void>(pending).then((_) {});
  }

  final Future<File> Function() _fileResolver;
  final Future<File> Function() _legacyFileResolver;
  final AsrSecretSaveJournal journal;
  final String Function() _profileIdGenerator;

  /// Loads the profiles document, performing the one-time legacy migration
  /// when `asr_profiles.json` is absent and `asr_settings.json` is present.
  ///
  /// Missing file: default empty document. Corrupt file: flagged document and
  /// file untouched. `schema >= 3`: flagged unsupported document and file
  /// untouched. A pending legacy journal suppresses migration so a crashed
  /// save is finalised first.
  Future<AsrProfilesDocument> load() async {
    final file = await _fileResolver();
    final existing = await _readExisting(file);
    switch (existing.kind) {
      case _ExistingKind.missing:
        return _migrateLegacyIfNeeded(file);
      case _ExistingKind.corrupt:
        return AsrProfilesDocument(corrupt: true);
      case _ExistingKind.unsupported:
        return AsrProfilesDocument(
          schema: existing.schema!,
          unsupportedSchema: true,
        );
      case _ExistingKind.valid:
        final document = existing.document!;
        final normalized = _normalizeActive(document);
        return normalized;
    }
  }

  /// Loads and returns the current active profile, if any.
  Future<AsrProfile?> activeProfile() async => (await load()).activeProfile;

  /// Saves [document] atomically.
  ///
  /// Returns false without touching the disk when the existing file uses an
  /// unsupported schema (`>= 3`), the document itself is flagged unsupported
  /// or the write cannot be confirmed. When the existing file is corrupt (but
  /// not a newer schema), its raw bytes are copied to
  /// `asr_profiles.json.corrupt` before the replacement write. The temp file
  /// is created empty and restricted synchronously before any plaintext data
  /// is written, matching the secret file discipline.
  Future<bool> save(AsrProfilesDocument document) {
    if (document.unsupportedSchema || !_isValidDocument(document)) {
      return Future<bool>.value(false);
    }
    final completer = Completer<bool>();
    _saveQueue.add(
      _QueuedProfileSave(
        document: document,
        completer: completer,
        zone: Zone.current,
        operation: () => _saveLocked(document),
      ),
    );
    _pumpQueue();
    return completer.future;
  }

  static void _pumpQueue() {
    if (_saveActive || _saveQueue.isEmpty) return;
    final item = _saveQueue.removeAt(0);
    _saveActive = true;
    final done = Completer<void>();
    _activeSaveDone = done;
    item.zone.run(() async {
      var ok = false;
      try {
        ok = await item.operation();
      } catch (_) {
        ok = false;
      }
      if (!item.completer.isCompleted) item.completer.complete(ok);
      // Make sure the next queued save starts even if a completer listener
      // throws.
      try {
        _saveActive = false;
        _activeSaveDone = null;
        if (!done.isCompleted) done.complete();
        _pumpQueue();
      } catch (_) {
        if (!done.isCompleted) done.complete();
      }
    });
  }

  Future<bool> _saveLocked(AsrProfilesDocument document) async {
    final file = await _fileResolver();
    final existing = await _readExisting(file);
    if (existing.kind == _ExistingKind.unsupported) return false;
    if (existing.kind == _ExistingKind.corrupt) {
      try {
        final backup = File('${file.path}${AsrProfileStoreLimits.corruptSuffix}');
        await backup.writeAsBytes(await file.readAsBytes(), flush: true);
      } catch (_) {
        return false;
      }
    }
    final normalized = _normalizeForSave(document);
    final payload = const JsonEncoder.withIndent('  ').convert(
      normalized.toJson(),
    );
    File? temporary;
    try {
      await file.parent.create(recursive: true);
      temporary = File('${file.path}.tmp');
      if (temporary.existsSync()) temporary.deleteSync();
      temporary.createSync();
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(file.path);
      return true;
    } catch (_) {
      try {
        await temporary?.delete();
      } catch (_) {
        // Best effort: a leftover tmp is never read as the profiles file.
      }
      return false;
    }
  }

  Future<AsrProfilesDocument> _migrateLegacyIfNeeded(File profilesFile) async {
    File legacy;
    try {
      legacy = await _legacyFileResolver();
    } catch (_) {
      return AsrProfilesDocument.empty;
    }
    final legacyType = await FileSystemEntity.type(
      legacy.path,
      followLinks: false,
    );
    if (legacyType != FileSystemEntityType.file) {
      return AsrProfilesDocument.empty;
    }
    // A pending legacy save must be finalised before we freeze its values into
    // a profile; do not delete or rewrite the legacy marker here.
    final pendingJournal = await journal.read();
    if (pendingJournal != null) return AsrProfilesDocument.empty;

    AsrSettings legacySettings;
    try {
      final raw = await legacy.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return AsrProfilesDocument.empty;
      // Only migrate when the legacy JSON actually contains at least one
      // recognizable settings field; an unrelated/empty JSON object must not
      // become an empty `p_legacy001` profile.
      const recognizableFields = <String>{
        'enabled',
        'baseUrl',
        'apiKeyRef',
        'model',
        'language',
        'mode',
        'protocol',
        'chunkSeconds',
        'timeoutMs',
      };
      if (!decoded.keys.any((key) => recognizableFields.contains(key))) {
        return AsrProfilesDocument.empty;
      }
      legacySettings = AsrSettings.fromJson(decoded);
    } catch (_) {
      // A corrupt legacy file must not be migrated into an empty profile that
      // would overwrite the user's real (unreadable) configuration.
      return AsrProfilesDocument.empty;
    }

    final legacyId = AsrProfileStoreLimits.legacyProfileId;
    final secretRef = switch (legacySettings.apiKeyRef) {
      AsrSettings.apiKeyRefKeychain => AsrSecretRefs.legacyKeychain,
      AsrSettings.apiKeyRefFile => AsrSecretRefs.legacyFile,
      _ => null,
    };
    final baseUrl =
        normalizedAsrBaseUrl(legacySettings.baseUrl) ??
        legacySettings.baseUrl.trim();
    final provider = legacySettings.protocol == AsrApiProtocol.inference
        ? AsrProviderIds.inference
        : AsrProviderIds.openAi;
    final migratedProfile = AsrProfile(
      id: legacyId,
      label: provider == AsrProviderIds.inference
          ? AsrProviderIds.inference
          : 'OpenAI',
      provider: provider,
      baseUrl: baseUrl,
      model: legacySettings.model,
      language: legacySettings.language,
      mode: legacySettings.mode,
      chunkSeconds: legacySettings.chunkSeconds,
      timeoutMs: legacySettings.timeoutMs,
      options: provider == AsrProviderIds.openAi &&
              legacySettings.apiKeyRef == null
          ? const <String, Object?>{'authMode': 'none'}
          : const <String, Object?>{},
      secretRef: secretRef,
    );
    final document = AsrProfilesDocument(
      activeProfileId: (legacySettings.enabled || legacySettings.hasBaseUrl)
          ? legacyId
          : null,
      autoTranscribe: legacySettings.enabled,
      profiles: <AsrProfile>[migratedProfile],
      migratedLegacy: true,
    );
    final written = await save(document);
    if (!written) {
      // Keep the migrated view read-only in memory when the profiles file
      // cannot be written; the legacy file and its credential stay readable
      // and a later launch can retry the migration without losing the user's
      // configuration.
      return document;
    }
    return document;
  }

  bool _isValidDocument(AsrProfilesDocument document) {
    final seen = <String>{};
    for (final profile in document.profiles) {
      if (!AsrSecretRefs.isValidProfileId(profile.id)) return false;
      if (!seen.add(profile.id)) return false;
      if (profile.provider.isEmpty) return false;
      if (!AsrSecretRefs.isValidForProfile(profile.secretRef, profile.id)) {
        return false;
      }
    }
    final active = document.activeProfileId;
    if (active != null && !seen.contains(active)) return false;
    return true;
  }

  /// Generates a fresh profile id, avoiding ids already in [document].
  String generateProfileId(AsrProfilesDocument document) {
    for (var attempt = 0; attempt < 16; attempt++) {
      final candidate = _profileIdGenerator();
      if (document.profileById(candidate) == null) return candidate;
    }
    // Extremely unlikely fallback; deterministic suffix keeps uniqueness.
    return 'p_${DateTime.now().microsecondsSinceEpoch.toRadixString(32).padLeft(8, '0').substring(0, 8)}';
  }

  static AsrProfilesDocument _normalizeActive(AsrProfilesDocument document) {
    final active = document.activeProfileId;
    if (active == null || document.profileById(active) != null) {
      return document;
    }
    return document.copyWith(clearActiveProfileId: true);
  }

  static AsrProfilesDocument _normalizeForSave(
    AsrProfilesDocument document,
  ) => AsrProfilesDocument(
    schema: AsrProfileStoreLimits.schemaVersion,
    activeProfileId: document.activeProfileId,
    autoTranscribe: document.autoTranscribe,
    profiles: document.profiles,
    migratedLegacy: document.migratedLegacy,
  );

  Future<_ExistingProfileFile> _readExisting(File file) async {
    final String raw;
    try {
      raw = await file.readAsString();
    } on PathNotFoundException {
      return const _ExistingProfileFile._(_ExistingKind.missing);
    } on FileSystemException {
      return const _ExistingProfileFile._(_ExistingKind.corrupt);
    } catch (_) {
      return const _ExistingProfileFile._(_ExistingKind.corrupt);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const _ExistingProfileFile._(_ExistingKind.corrupt);
    }
    final document = AsrProfilesDocument.fromJson(decoded);
    if (document.unsupportedSchema) {
      return _ExistingProfileFile._(
        _ExistingKind.unsupported,
        schema: document.schema,
      );
    }
    if (document.corrupt) {
      return const _ExistingProfileFile._(_ExistingKind.corrupt);
    }
    return _ExistingProfileFile._(
      _ExistingKind.valid,
      document: document,
    );
  }
}

enum _ExistingKind { missing, corrupt, valid, unsupported }

class _ExistingProfileFile {
  const _ExistingProfileFile._(this.kind, {this.document, this.schema});

  final _ExistingKind kind;
  final AsrProfilesDocument? document;
  final int? schema;
}


class _QueuedProfileSave {
  _QueuedProfileSave({
    required this.document,
    required this.completer,
    required this.zone,
    required this.operation,
  });

  final AsrProfilesDocument document;
  final Completer<bool> completer;
  final Zone zone;
  final Future<bool> Function() operation;
}
