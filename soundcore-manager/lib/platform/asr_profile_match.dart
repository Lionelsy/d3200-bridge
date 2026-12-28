// Saved-configuration identity and credential fingerprint for the ASR profile
// verification gate. Pure functions over AsrProfile and AsrSecretBundle: no
// I/O, no network, no runtime state.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'asr_profile.dart';
import 'asr_provider_adapter.dart';
import 'asr_secret_bundle.dart';

/// Whether [draft] is the same saved configuration as [saved].
///
/// `verifiedAt` and `secretRef` are markers rather than configuration and are
/// ignored. The in-memory runtime token option never persists, so it is
/// dropped from both option maps before the shallow comparison; option
/// defaults are never normalized.
bool asrProfileMatchesSaved(AsrProfile draft, AsrProfile? saved) {
  if (saved == null) return false;
  if (draft.id != saved.id ||
      draft.provider != saved.provider ||
      draft.label != saved.label ||
      draft.baseUrl != saved.baseUrl ||
      draft.model != saved.model ||
      draft.language != saved.language ||
      draft.mode != saved.mode ||
      draft.chunkSeconds != saved.chunkSeconds ||
      draft.timeoutMs != saved.timeoutMs) {
    return false;
  }
  return mapEquals(
    _withoutRuntimeToken(draft.options),
    _withoutRuntimeToken(saved.options),
  );
}

Map<String, Object?> _withoutRuntimeToken(Map<String, Object?> options) {
  if (!options.containsKey(AsrLocalEngineOptions.optionLocalEngineToken)) {
    return options;
  }
  return Map<String, Object?>.of(options)
    ..remove(AsrLocalEngineOptions.optionLocalEngineToken);
}

/// Lowercase hex SHA-256 of the canonical JSON credential bundle.
///
/// Deterministic and non-reversible: never log, persist or display the result.
String asrCredentialFingerprint(AsrSecretBundle bundle) {
  final bytes = utf8.encode(jsonEncode(bundle.toJson()));
  final digest = SHA256Digest();
  digest.update(bytes, 0, bytes.length);
  final output = Uint8List(32);
  digest.doFinal(output, 0);
  final buffer = StringBuffer();
  for (final byte in output) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}
