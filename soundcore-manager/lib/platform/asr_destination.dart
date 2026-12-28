import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../l10n/app_l10n.dart';
import 'asr_config.dart';
import 'asr_profile.dart';
import 'asr_provider_adapter.dart';

/// Immutable identity of the transcription destination a task is authorized
/// to use.
///
/// Built only from the configured profile (or the legacy settings snapshot):
/// runtime engine addresses, per-spawn tokens and fallback models never take
/// part in the identity, so an engine restart is not a destination change.
/// [label] is display-only and excluded from equality and hashing.
@immutable
class TranscriptionDestination {
  const TranscriptionDestination({
    required this.profileId,
    required this.provider,
    required this.mode,
    required this.scheme,
    required this.host,
    required this.port,
    required this.basePath,
    required this.model,
    required this.engineKind,
    required this.optionsSignature,
    required this.credentialScope,
    required this.credentialVersion,
    this.label,
  });

  /// Scheme used for the built-in local engine profile.
  static const String schemeLocalEngine = 'local-engine';

  /// Scheme used when a profile relies on the provider's default address.
  static const String schemeProviderDefault = 'provider-default';

  final String profileId;
  final String provider;
  final String mode;
  final String scheme;
  final String host;
  final int port;
  final String basePath;
  final String model;
  final String engineKind;
  final String optionsSignature;

  /// Credential scope key. It is an identity field only: it is never printed
  /// by [toString] and never rendered to the user.
  final String credentialScope;
  final int credentialVersion;

  /// Display-only label; not part of the identity.
  final String? label;

  bool get isLocalEngine => scheme == schemeLocalEngine;

  /// Host plus an explicit non-default port. Default ports are omitted; a
  /// non-default port is always shown (for example port 80 on `https`).
  String get hostLabel {
    final value = host;
    if (value.isEmpty) return value;
    final defaultPort = switch (scheme) {
      'https' || 'wss' => 443,
      'http' || 'ws' => 80,
      _ => -1,
    };
    if (port <= 0 || port == defaultPort) return value;
    return '$value:$port';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionDestination &&
          other.profileId == profileId &&
          other.provider == provider &&
          other.mode == mode &&
          other.scheme == scheme &&
          other.host == host &&
          other.port == port &&
          other.basePath == basePath &&
          other.model == model &&
          other.engineKind == engineKind &&
          other.optionsSignature == optionsSignature &&
          other.credentialScope == credentialScope &&
          other.credentialVersion == credentialVersion;

  @override
  int get hashCode => Object.hash(
    profileId,
    provider,
    mode,
    scheme,
    host,
    port,
    basePath,
    model,
    engineKind,
    optionsSignature,
    credentialScope,
    credentialVersion,
  );

  /// Never includes [credentialScope] or [label]: the scope names the
  /// credential entry and must not reach logs or diagnostics.
  @override
  String toString() =>
      'TranscriptionDestination(profileId: $profileId, provider: $provider, '
      'mode: $mode, scheme: $scheme, host: $host, port: $port, '
      'basePath: $basePath, model: $model, engineKind: $engineKind, '
      'optionsSignature: $optionsSignature, '
      'credentialVersion: $credentialVersion)';
}

const Set<String> _doubaoOptionKeys = <String>{'authMode', 'resourceId'};
const Set<String> _lfasrOptionKeys = <String>{'fileMode', 'iatBaseUrl'};
const Set<String> _localEngineOptionKeys = <String>{
  AsrLocalEngineOptions.optionEngine,
  AsrLocalEngineOptions.optionModelId,
  AsrLocalEngineOptions.optionOfflineModelId,
};

bool _isLocalEngineProfile(AsrProfile profile) =>
    profile.provider == AsrProviderIds.inference &&
    profile.optionString(AsrLocalEngineOptions.optionEngine) ==
        AsrLocalEngineOptions.enginePcm2text;

/// Canonical signature over the identity-relevant options of [profile].
///
/// Keys are restricted to the provider's allowlist and sorted; a key is only
/// emitted when present and non-null, so an absent option and an explicit
/// null are identical. Returns null when a value cannot be encoded.
String? _optionsSignatureFor(AsrProfile profile, {required bool localEngine}) {
  final Set<String> allowlist;
  if (localEngine) {
    allowlist = _localEngineOptionKeys;
  } else if (profile.provider == AsrProviderIds.doubaoStream) {
    allowlist = _doubaoOptionKeys;
  } else if (profile.provider == AsrProviderIds.xfyunLfasr) {
    allowlist = _lfasrOptionKeys;
  } else {
    return '';
  }
  final keys = <String>[];
  for (final key in allowlist) {
    if (profile.options[key] != null) keys.add(key);
  }
  keys.sort();
  if (keys.isEmpty) return '';
  final buffer = StringBuffer();
  for (final key in keys) {
    try {
      buffer.write('$key=${jsonEncode(profile.options[key])};');
    } catch (_) {
      return null;
    }
  }
  return buffer.toString();
}

/// Parses a configured base address using the same acceptance rules as the
/// rest of the ASR configuration (http/https/ws/wss, host required, no
/// credentials, query or fragment).
({String scheme, String host, int port, String basePath})? _parseAddress(
  String raw,
) {
  final normalized = normalizedAsrBaseUrl(raw);
  if (normalized == null) return null;
  final uri = Uri.parse(normalized);
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return null;
  final int port;
  if (uri.hasPort) {
    port = uri.port;
  } else {
    port = scheme == 'https' || scheme == 'wss' ? 443 : 80;
  }
  var basePath = uri.path;
  while (basePath.endsWith('/')) {
    basePath = basePath.substring(0, basePath.length - 1);
  }
  return (scheme: scheme, host: host, port: port, basePath: basePath);
}

/// Builds the destination identity for a configured [sourceProfile].
///
/// Returns null when the profile names a base address that is rejected, so
/// callers fail closed instead of locking a destination that cannot be
/// normalized.
TranscriptionDestination? transcriptionDestinationForProfile(
  AsrProfile sourceProfile, {
  required int credentialVersion,
}) {
  final localEngine = _isLocalEngineProfile(sourceProfile);
  final optionsSignature = _optionsSignatureFor(
    sourceProfile,
    localEngine: localEngine,
  );
  if (optionsSignature == null) return null;
  final String scheme;
  final String host;
  final int port;
  final String basePath;
  if (localEngine) {
    scheme = TranscriptionDestination.schemeLocalEngine;
    host = '';
    port = -1;
    basePath = '';
  } else {
    final rawBase = sourceProfile.baseUrl.trim();
    if (rawBase.isEmpty) {
      scheme = TranscriptionDestination.schemeProviderDefault;
      host = '';
      port = -1;
      basePath = '';
    } else {
      final parsed = _parseAddress(rawBase);
      if (parsed == null) return null;
      scheme = parsed.scheme;
      host = parsed.host;
      port = parsed.port;
      basePath = parsed.basePath;
    }
  }
  return TranscriptionDestination(
    profileId: sourceProfile.id,
    provider: sourceProfile.provider,
    mode: sourceProfile.mode.name,
    scheme: scheme,
    host: host,
    port: port,
    basePath: basePath,
    model: localEngine
        ? AsrLocalEngineOptions.effectiveOfflineModelIdOf(sourceProfile)
        : sourceProfile.model,
    engineKind: localEngine ? AsrLocalEngineOptions.enginePcm2text : '',
    optionsSignature: optionsSignature,
    credentialScope: '${sourceProfile.id}|${sourceProfile.secretRef ?? ''}',
    credentialVersion: credentialVersion,
    label: sourceProfile.label,
  );
}

/// Builds the destination identity for the pre-profile legacy settings.
///
/// Returns null when there is no parsed [endpoint] (unconfigured or invalid
/// address) or when the stored address cannot be normalized.
TranscriptionDestination? transcriptionDestinationForLegacy(
  AsrSettings settings,
  AsrEndpoint? endpoint, {
  required int credentialVersion,
}) {
  if (endpoint == null) return null;
  final parsed = _parseAddress(settings.baseUrl);
  if (parsed == null) return null;
  final protocol = settings.protocol;
  final provider = protocol == AsrApiProtocol.inference
      ? AsrProviderIds.inference
      : AsrProviderIds.openAi;
  return TranscriptionDestination(
    profileId: 'legacy',
    provider: provider,
    mode: protocol.wireName,
    scheme: parsed.scheme,
    host: parsed.host,
    port: parsed.port,
    basePath: parsed.basePath,
    model: settings.model.trim(),
    engineKind: '',
    optionsSignature: '',
    credentialScope: 'legacy|${settings.apiKeyRef ?? ''}',
    credentialVersion: credentialVersion,
    label: null,
  );
}

/// Renders [d] for the user using only its label and host.
///
/// A null destination renders the off/unavailable state selected by [off].
String describeTranscriptionDestination(
  AppLocalizations l,
  TranscriptionDestination? d, {
  required bool off,
}) {
  if (d == null) {
    return off
        ? l.libraryAsrDestinationOff
        : l.libraryAsrDestinationUnavailable;
  }
  final trimmedLabel = d.label?.trim() ?? '';
  final String label;
  if (trimmedLabel.isNotEmpty) {
    label = trimmedLabel;
  } else if (d.isLocalEngine) {
    label = l.settingsAsrLocalProfileLabel;
  } else {
    label = d.provider;
  }
  final String host;
  if (d.isLocalEngine) {
    host = l.libraryAsrDestinationLocalHost;
  } else if (d.scheme == TranscriptionDestination.schemeProviderDefault ||
      d.host.isEmpty) {
    host = l.libraryAsrDestinationDefaultHost;
  } else {
    host = d.hostLabel;
  }
  return l.libraryAsrDestinationWithHost(label, host);
}

/// Describes which identity aspects changed between [previous] and [next].
///
/// Fragments are ordered model, mode, credentials, settings and joined with
/// [AppLocalizations.libraryAsrDestinationChangeJoin]; when only non-identity
/// fields (or nothing) differ, the generic settings fragment is returned.
String describeTranscriptionDestinationChange(
  AppLocalizations l,
  TranscriptionDestination previous,
  TranscriptionDestination next,
) {
  final fragments = <String>[];
  if (previous.model != next.model) {
    fragments.add(l.libraryAsrDestinationChangeModel);
  }
  if (previous.mode != next.mode) {
    fragments.add(l.libraryAsrDestinationChangeMode);
  }
  if (previous.credentialScope != next.credentialScope ||
      previous.credentialVersion != next.credentialVersion) {
    fragments.add(l.libraryAsrDestinationChangeCredentials);
  }
  if (previous.provider != next.provider ||
      previous.scheme != next.scheme ||
      previous.host != next.host ||
      previous.port != next.port ||
      previous.basePath != next.basePath ||
      previous.engineKind != next.engineKind ||
      previous.optionsSignature != next.optionsSignature) {
    fragments.add(l.libraryAsrDestinationChangeSettings);
  }
  if (fragments.isEmpty) {
    return l.libraryAsrDestinationChangeSettings;
  }
  var joined = fragments.first;
  for (final fragment in fragments.skip(1)) {
    joined = l.libraryAsrDestinationChangeJoin(joined, fragment);
  }
  return joined;
}
