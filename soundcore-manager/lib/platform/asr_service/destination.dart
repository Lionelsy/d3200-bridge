part of '../asr_service.dart';

/// Credential scope key of [profile]: its profile id and secret reference.
///
/// Kept in one place so the getter, the serial bumps and the persisted
/// destination always agree on the scope string.
String _credentialScopeForProfile(AsrProfile profile) =>
    '${profile.id}|${profile.secretRef ?? ''}';

extension AsrServiceDestination on AsrService {
  /// Records that the credential material behind [scope] changed.
  void _bumpCredentialSerial(String scope) {
    _credentialSerials[scope] = (_credentialSerials[scope] ?? 0) + 1;
  }

  /// Bumps the current scope of the profile stored for [profileId], if any.
  void _bumpCredentialSerialForProfileId(String? profileId) {
    if (profileId == null) return;
    final profile = _profilesDocument.profileById(profileId);
    if (profile == null) return;
    _bumpCredentialSerial(_credentialScopeForProfile(profile));
  }

  /// Synchronous, side-effect-free snapshot of the destination a local-file
  /// transcription would use right now.
  ///
  /// Reads only in-memory configuration state: it never loads, probes,
  /// resolves secrets, restarts the local engine or touches health and
  /// events. Returns null when no usable destination can be derived
  /// (fail-closed).
  TranscriptionDestination? get localTranscriptionDestination {
    try {
      if (profilesEnabled) {
        if (!_profilesLoaded ||
            _profileUnsupportedSchema ||
            _profileCorrupt ||
            _profileBlocked ||
            _secretSavePending) {
          return null;
        }
        final profile = _runtimeActiveProfile;
        if (profile == null) return null;
        final adapter = AsrProviderRegistry.byId(profile.provider);
        if (adapter == null) return null;
        if (adapter.capabilities.requiresBaseUrl &&
            profile.baseUrl.trim().isEmpty) {
          return null;
        }
        final version = AsrSecretRefs.isLegacy(profile.secretRef)
            ? _legacyCredentialSerial
            : (_credentialSerials[_credentialScopeForProfile(profile)] ?? 0);
        return transcriptionDestinationForProfile(
          profile,
          credentialVersion: version,
        );
      }
      final endpoint = _endpoint;
      if (endpoint == null) return null;
      return transcriptionDestinationForLegacy(
        _settings,
        endpoint,
        credentialVersion: _legacyCredentialSerial,
      );
    } catch (_) {
      // The getter runs at loop boundaries and must never throw.
      return null;
    }
  }
}
