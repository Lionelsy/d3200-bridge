import 'dart:math';

import 'package:flutter/foundation.dart';

import 'asr_config.dart';

/// Provider identifiers accepted in `asr_profiles.json`.
///
/// The wire values are persistent data: never rename an existing id.
class AsrProviderIds {
  AsrProviderIds._();

  static const String openAi = 'openAi';
  static const String inference = 'inference';
  static const String doubaoStream = 'doubaoStream';
  static const String xfyunIat = 'xfyunIat';
  static const String xfyunLfasr = 'xfyunLfasr';
  static const String xfyunRtasr = 'xfyunRtasr';
}

/// Secret reference schemes stored in `AsrProfile.secretRef`.
///
/// Legacy refs point at the pre-profile storage and are read-only during
/// migration; the moment a migrated profile is saved the editor writes a new
/// profile-scoped entry.
class AsrSecretRefs {
  AsrSecretRefs._();

  static const String legacyKeychain = 'legacy-keychain';
  static const String legacyFile = 'legacy-file0600';

  static String keychain(String profileId) => 'keychain:$profileId';
  static String file(String profileId) => 'file0600:$profileId';
  static String memory(String profileId) => 'memory:$profileId';

  static bool isLegacy(String? ref) =>
      ref == legacyKeychain || ref == legacyFile;

  /// Parses `keychain:<id>`, `file0600:<id>` and `memory:<id>`.
  ///
  /// Returns null for legacy refs, null/empty or malformed values so callers
  /// fail closed instead of guessing a backend.
  static ({String backend, String profileId})? parseScoped(String? ref) {
    if (ref == null || ref.isEmpty) return null;
    final index = ref.indexOf(':');
    if (index <= 0 || index == ref.length - 1) return null;
    final backend = ref.substring(0, index);
    final profileId = ref.substring(index + 1);
    if (backend != 'keychain' &&
        backend != AsrSettings.apiKeyRefFile &&
        backend != AsrSettings.apiKeyRefMemory) {
      return null;
    }
    if (!isValidProfileId(profileId)) return null;
    return (backend: backend, profileId: profileId);
  }

  static final RegExp _profileIdPattern = RegExp(r'^p_[a-z0-9_]{1,32}$');

  static bool isValidProfileId(String? id) =>
      id != null && _profileIdPattern.hasMatch(id);

  /// A profile may only reference its own scoped credential entry, or one of
  /// the two read-only legacy references left by the pre-profile build.
  static bool isValidForProfile(String? ref, String profileId) {
    if (ref == null || ref.isEmpty) return true;
    if (isLegacy(ref)) return true;
    final parsed = parseScoped(ref);
    return parsed != null && parsed.profileId == profileId;
  }
}

/// Immutable persisted configuration for one transcription provider profile.
@immutable
class AsrProfile {
  AsrProfile({
    required this.id,
    required this.label,
    required this.provider,
    String baseUrl = '',
    String model = '',
    String language = '',
    this.mode = AsrMode.auto,
    int chunkSeconds = 6,
    int timeoutMs = 15000,
    Map<String, Object?> options = const <String, Object?>{},
    this.secretRef,
    this.verifiedAt,
  }) : baseUrl = baseUrl.trim(),
       model = model.trim(),
       language = language.trim(),
       chunkSeconds = chunkSeconds.clamp(1, 60),
       timeoutMs = timeoutMs.clamp(1000, 120000),
       options = Map<String, Object?>.unmodifiable(options);

  final String id;
  final String label;
  final String provider;
  final String baseUrl;
  final String model;
  final String language;
  final AsrMode mode;
  final int chunkSeconds;
  final int timeoutMs;

  /// Non-sensitive adapter options (for example `resourceId`, `authMode`).
  /// Unknown keys are preserved verbatim across load/save.
  final Map<String, Object?> options;
  final String? secretRef;

  /// Last successful verification timestamp (ISO-8601 UTC), UI badge only.
  final String? verifiedAt;

  String? optionString(String key) {
    final value = options[key];
    return value is String ? value : null;
  }

  bool get hasBaseUrl => baseUrl.isNotEmpty;
  bool get hasVerifiedAt => verifiedAt != null && verifiedAt!.isNotEmpty;

  AsrProfile copyWith({
    String? label,
    String? provider,
    String? baseUrl,
    String? model,
    String? language,
    AsrMode? mode,
    int? chunkSeconds,
    int? timeoutMs,
    Map<String, Object?>? options,
    Object? secretRef = _sentinel,
    Object? verifiedAt = _sentinel,
  }) {
    return AsrProfile(
      id: id,
      label: label ?? this.label,
      provider: provider ?? this.provider,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
      language: language ?? this.language,
      mode: mode ?? this.mode,
      chunkSeconds: chunkSeconds ?? this.chunkSeconds,
      timeoutMs: timeoutMs ?? this.timeoutMs,
      options: options ?? this.options,
      secretRef: identical(secretRef, _sentinel)
          ? this.secretRef
          : secretRef as String?,
      verifiedAt: identical(verifiedAt, _sentinel)
          ? this.verifiedAt
          : verifiedAt as String?,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    'provider': provider,
    'baseUrl': baseUrl,
    'model': model,
    'language': language,
    'mode': mode.wireName,
    'chunkSeconds': chunkSeconds,
    'timeoutMs': timeoutMs,
    'options': options,
    'secretRef': secretRef,
    'verifiedAt': verifiedAt,
  };

  /// Parses one persisted profile. Returns null when required identity fields
  /// are missing or malformed; callers treat that as corrupt fail-closed.
  static AsrProfile? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final provider = raw['provider'];
    if (id is! String || !AsrSecretRefs.isValidProfileId(id)) return null;
    if (provider is! String || provider.isEmpty) return null;
    final label = raw['label'];
    final baseUrl = raw['baseUrl'];
    final model = raw['model'];
    final language = raw['language'];
    final mode = raw['mode'];
    final chunkSeconds = raw['chunkSeconds'];
    final timeoutMs = raw['timeoutMs'];
    final options = raw['options'];
    final secretRef = raw['secretRef'];
    final verifiedAt = raw['verifiedAt'];
    if ((label != null && label is! String) ||
        (baseUrl != null && baseUrl is! String) ||
        (model != null && model is! String) ||
        (language != null && language is! String) ||
        (mode != null && mode is! String) ||
        (chunkSeconds != null && chunkSeconds is! int) ||
        (timeoutMs != null && timeoutMs is! int) ||
        (options != null && options is! Map) ||
        (secretRef != null && secretRef is! String) ||
        (verifiedAt != null && verifiedAt is! String)) {
      return null;
    }
    AsrMode? parsedMode;
    if (mode == null) {
      parsedMode = AsrMode.auto;
    } else {
      for (final value in AsrMode.values) {
        if (value.wireName == mode) {
          parsedMode = value;
          break;
        }
      }
    }
    if (parsedMode == null) return null;
    final parsedOptions = <String, Object?>{};
    if (options is Map) {
      for (final entry in options.entries) {
        if (entry.key is! String) return null;
        parsedOptions[entry.key as String] = entry.value;
      }
    }
    final normalizedLabel = (label as String?)?.trim() ?? '';
    final normalizedSecretRef = (secretRef as String?)?.trim() ?? '';
    final normalizedVerifiedAt = (verifiedAt as String?)?.trim() ?? '';
    final secretRefValue = normalizedSecretRef.isEmpty
        ? null
        : normalizedSecretRef;
    if (!AsrSecretRefs.isValidForProfile(secretRefValue, id)) return null;
    return AsrProfile(
      id: id,
      label: normalizedLabel.isEmpty ? provider : normalizedLabel,
      provider: provider,
      baseUrl: (baseUrl as String?) ?? '',
      model: (model as String?) ?? '',
      language: (language as String?) ?? '',
      mode: parsedMode,
      chunkSeconds: (chunkSeconds as int?) ?? 6,
      timeoutMs: (timeoutMs as int?) ?? 15000,
      options: parsedOptions,
      secretRef: secretRefValue,
      verifiedAt: normalizedVerifiedAt.isEmpty ? null : normalizedVerifiedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AsrProfile &&
      other.id == id &&
      other.label == label &&
      other.provider == provider &&
      other.baseUrl == baseUrl &&
      other.model == model &&
      other.language == language &&
      other.mode == mode &&
      other.chunkSeconds == chunkSeconds &&
      other.timeoutMs == timeoutMs &&
      mapEquals(other.options, options) &&
      other.secretRef == secretRef &&
      other.verifiedAt == verifiedAt;

  @override
  int get hashCode => Object.hash(
    id,
    label,
    provider,
    baseUrl,
    model,
    language,
    mode,
    chunkSeconds,
    timeoutMs,
    Object.hashAllUnordered(
      options.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
    secretRef,
    verifiedAt,
  );

  @override
  String toString() =>
      'AsrProfile(id: $id, provider: $provider, label: $label, '
      'secretRef: $secretRef, verifiedAt: $verifiedAt)';
}

/// Result of reading `asr_profiles.json` (and possibly migrating the legacy
/// `asr_settings.json`).
@immutable
class AsrProfilesDocument {
  AsrProfilesDocument({
    this.schema = AsrProfileStoreLimits.schemaVersion,
    this.activeProfileId,
    bool? autoTranscribe,
    List<AsrProfile> profiles = const <AsrProfile>[],
    this.corrupt = false,
    this.unsupportedSchema = false,
    this.migratedLegacy = false,
  }) : autoTranscribe = autoTranscribe ?? (activeProfileId != null),
       profiles = List<AsrProfile>.unmodifiable(profiles);

  static final AsrProfilesDocument empty = AsrProfilesDocument();

  final int schema;
  final String? activeProfileId;

  /// Independent user preference for live auto-transcription during recordings.
  ///
  /// Kept separate from [activeProfileId] so disabling live auto-transcription
  /// preserves the selected profile for offline transcription, and switching
  /// Mode to Off temporarily preserves the user's auto-transcribe intent.
  final bool autoTranscribe;

  final List<AsrProfile> profiles;

  /// The on-disk JSON could not be parsed; the file was left untouched.
  final bool corrupt;

  /// The on-disk schema is newer than this build; the file was left untouched.
  final bool unsupportedSchema;

  /// This load performed the one-time legacy migration.
  final bool migratedLegacy;

  AsrProfile? get activeProfile {
    final id = activeProfileId;
    if (id == null) return null;
    for (final profile in profiles) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  AsrProfile? profileById(String? id) {
    if (id == null) return null;
    for (final profile in profiles) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  AsrProfilesDocument copyWith({
    String? activeProfileId,
    bool clearActiveProfileId = false,
    bool? autoTranscribe,
    List<AsrProfile>? profiles,
    bool? corrupt,
    bool? unsupportedSchema,
    bool? migratedLegacy,
  }) {
    return AsrProfilesDocument(
      schema: schema,
      activeProfileId: clearActiveProfileId
          ? null
          : (activeProfileId ?? this.activeProfileId),
      autoTranscribe: autoTranscribe ?? this.autoTranscribe,
      profiles: profiles ?? this.profiles,
      corrupt: corrupt ?? this.corrupt,
      unsupportedSchema: unsupportedSchema ?? this.unsupportedSchema,
      migratedLegacy: migratedLegacy ?? this.migratedLegacy,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': schema,
    'activeProfileId': activeProfileId,
    'autoTranscribe': autoTranscribe,
    'profiles': profiles.map((profile) => profile.toJson()).toList(),
  };

  /// Parses persisted JSON.
  ///
  /// `schema >= 3` returns an empty document flagged [unsupportedSchema]
  /// without inspecting profiles. Missing/invalid schema or malformed entries
  /// return a document flagged [corrupt].
  static AsrProfilesDocument fromJson(Object? decoded) {
    if (decoded is! Map) return _corrupt();
    final schema = decoded['schema'];
    if (schema is int && schema >= 3) {
      return AsrProfilesDocument(
        schema: schema,
        unsupportedSchema: true,
      );
    }
    if (schema != AsrProfileStoreLimits.schemaVersion) return _corrupt();
    final rawProfiles = decoded['profiles'];
    if (rawProfiles is! List) return _corrupt();
    final profiles = <AsrProfile>[];
    final seen = <String>{};
    for (final raw in rawProfiles) {
      final profile = AsrProfile.tryFromJson(raw);
      if (profile == null || !seen.add(profile.id)) return _corrupt();
      profiles.add(profile);
    }
    final rawAutoTranscribe = decoded['autoTranscribe'];
    if (rawAutoTranscribe != null && rawAutoTranscribe is! bool) {
      return _corrupt();
    }
    final active = decoded['activeProfileId'];
    if (active != null && active is! String) return _corrupt();
    final activeId = active is String && active.isNotEmpty ? active : null;
    if (activeId != null && !seen.contains(activeId)) {
      // A dangling active id is treated as "off" without discarding profiles.
      return AsrProfilesDocument(
        activeProfileId: null,
        autoTranscribe: rawAutoTranscribe is bool ? rawAutoTranscribe : false,
        profiles: profiles,
      );
    }
    return AsrProfilesDocument(
      activeProfileId: activeId,
      autoTranscribe: rawAutoTranscribe is bool
          ? rawAutoTranscribe
          : activeId != null,
      profiles: profiles,
    );
  }

  static AsrProfilesDocument _corrupt() =>
      AsrProfilesDocument(corrupt: true);
}

/// Schema constants shared by profile persistence and tests.
class AsrProfileStoreLimits {
  AsrProfileStoreLimits._();

  static const int schemaVersion = 2;
  static const String fileName = 'asr_profiles.json';
  static const String legacyFileName = 'asr_settings.json';
  static const String corruptSuffix = '.corrupt';
  static const String legacyProfileId = 'p_legacy001';

  static const String _alphabet = 'abcdefghijklmnopqrstuvwxyz234567';

  /// Generates `p_` + 8 lowercase base32 characters.
  static String generateProfileId([Random? random]) {
    final rng = random ?? Random.secure();
    final buffer = StringBuffer('p_');
    for (var i = 0; i < 8; i++) {
      buffer.write(_alphabet[rng.nextInt(_alphabet.length)]);
    }
    return buffer.toString();
  }
}

const Object _sentinel = Object();
