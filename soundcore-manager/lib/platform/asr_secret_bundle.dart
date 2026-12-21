import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'asr_profile.dart';

/// Canonical secret field names stored inside one profile bundle item.
class AsrSecretFields {
  AsrSecretFields._();

  static const String apiKey = 'apiKey';
  static const String appId = 'appId';
  static const String apiSecret = 'apiSecret';
  static const String accessToken = 'accessToken';

  static const List<String> all = <String>[
    apiKey,
    appId,
    apiSecret,
    accessToken,
  ];
}

/// Immutable multi-field credential bundle for one provider profile.
///
/// Stored as one JSON string in a single Keychain item (or 0600 container
/// file). Empty fields are omitted from JSON and read back as empty strings.
/// Any non-empty field containing characters outside printable ASCII
/// (0x21–0x7E) makes the whole bundle invalid: callers reject instead of
/// trimming or reinterpreting.
@immutable
class AsrSecretBundle {
  const AsrSecretBundle({
    this.apiKey = '',
    this.appId = '',
    this.apiSecret = '',
    this.accessToken = '',
  });

  static const AsrSecretBundle empty = AsrSecretBundle();

  final String apiKey;
  final String appId;
  final String apiSecret;
  final String accessToken;

  String field(String name) => switch (name) {
    AsrSecretFields.apiKey => apiKey,
    AsrSecretFields.appId => appId,
    AsrSecretFields.apiSecret => apiSecret,
    AsrSecretFields.accessToken => accessToken,
    _ => '',
  };

  AsrSecretBundle withField(String name, String value) => AsrSecretBundle(
    apiKey: name == AsrSecretFields.apiKey ? value : apiKey,
    appId: name == AsrSecretFields.appId ? value : appId,
    apiSecret: name == AsrSecretFields.apiSecret ? value : apiSecret,
    accessToken: name == AsrSecretFields.accessToken ? value : accessToken,
  );

  bool get isEmpty =>
      apiKey.isEmpty &&
      appId.isEmpty &&
      apiSecret.isEmpty &&
      accessToken.isEmpty;

  bool get isNotEmpty => !isEmpty;

  Iterable<String> get values sync* {
    if (apiKey.isNotEmpty) yield apiKey;
    if (appId.isNotEmpty) yield appId;
    if (apiSecret.isNotEmpty) yield apiSecret;
    if (accessToken.isNotEmpty) yield accessToken;
  }

  /// Copy containing only fields allowed by a provider secret schema.
  AsrSecretBundle filteredTo(Set<String> fields) => AsrSecretBundle(
    apiKey: fields.contains(AsrSecretFields.apiKey) ? apiKey : '',
    appId: fields.contains(AsrSecretFields.appId) ? appId : '',
    apiSecret: fields.contains(AsrSecretFields.apiSecret) ? apiSecret : '',
    accessToken: fields.contains(AsrSecretFields.accessToken) ? accessToken : '',
  );

  /// True when every non-empty field uses only printable ASCII 0x21–0x7E.
  bool get isValid {
    for (final value in values) {
      if (!isValidSecretFieldValue(value)) return false;
    }
    return true;
  }

  /// Names of fields that violate the printable-ASCII control rule.
  List<String> get invalidFields {
    final invalid = <String>[];
    for (final name in AsrSecretFields.all) {
      final value = field(name);
      if (value.isNotEmpty && !isValidSecretFieldValue(value)) {
        invalid.add(name);
      }
    }
    return invalid;
  }

  /// JSON object with empty fields omitted.
  Map<String, String> toJson() {
    final json = <String, String>{};
    for (final name in AsrSecretFields.all) {
      final value = field(name);
      if (value.isNotEmpty) json[name] = value;
    }
    return json;
  }

  String toJsonString() => jsonEncode(toJson());

  /// Parses a stored JSON object. Returns null on malformed input, wrong value
  /// types or non-finite values; callers treat that as "no usable secret".
  static AsrSecretBundle? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    var apiKey = '';
    var appId = '';
    var apiSecret = '';
    var accessToken = '';
    for (final entry in decoded.entries) {
      final key = entry.key;
      if (key is! String) return null;
      final value = entry.value;
      if (!AsrSecretFields.all.contains(key)) continue;
      if (value is! String) return null;
      switch (key) {
        case AsrSecretFields.apiKey:
          apiKey = value;
        case AsrSecretFields.appId:
          appId = value;
        case AsrSecretFields.apiSecret:
          apiSecret = value;
        case AsrSecretFields.accessToken:
          accessToken = value;
      }
    }
    return AsrSecretBundle(
      apiKey: apiKey,
      appId: appId,
      apiSecret: apiSecret,
      accessToken: accessToken,
    );
  }

  static AsrSecretBundle parseOrEmpty(String? raw) =>
      tryParse(raw) ?? AsrSecretBundle.empty;

  @override
  bool operator ==(Object other) =>
      other is AsrSecretBundle &&
      other.apiKey == apiKey &&
      other.appId == appId &&
      other.apiSecret == apiSecret &&
      other.accessToken == accessToken;

  @override
  int get hashCode => Object.hash(apiKey, appId, apiSecret, accessToken);

  @override
  String toString() {
    final present = AsrSecretFields.all
        .where((name) => field(name).isNotEmpty)
        .join(', ');
    return 'AsrSecretBundle(present: [$present])';
  }
}

/// Printable ASCII 0x21 (`!`) through 0x7E (`~`), no spaces/controls/non-ASCII.
bool isValidSecretFieldValue(String value) {
  for (final unit in value.codeUnits) {
    if (unit < 0x21 || unit > 0x7e) return false;
  }
  return true;
}

/// One authentication mode's credential requirements.
@immutable
class AsrSecretMode {
  const AsrSecretMode({
    this.required = const <String>{},
    this.optional = const <String>{},
  });

  final Set<String> required;
  final Set<String> optional;

  Set<String> get fields => <String>{...required, ...optional};
}

/// Declarative description of the credential fields a provider needs.
///
/// The editor UI renders credential inputs from this schema; no provider
/// special-casing belongs in the widget layer.
@immutable
class AsrSecretSchema {
  const AsrSecretSchema({
    required this.modes,
    required this.defaultMode,
    this.optionFields = const <String, List<String>>{},
  });

  /// Mode name -> requirements. Doubao has `appKey` and `apiKey`; most
  /// providers expose a single default mode.
  final Map<String, AsrSecretMode> modes;
  final String defaultMode;

  /// Optional selectable option values (option key -> allowed values). An
  /// empty map with an option key present means a free-form text input.
  final Map<String, List<String>> optionFields;

  static const String authModeOption = 'authMode';

  /// Explicit "no credentials required" auth mode (for example a local
  /// OpenAI-compatible endpoint). Persisted in `profile.options`.
  static const String authModeNone = 'none';

  String resolveModeName(AsrProfile profile) {
    final configured = profile.optionString(authModeOption);
    if (configured != null && modes.containsKey(configured)) {
      return configured;
    }
    if (modes.containsKey(defaultMode)) return defaultMode;
    return modes.keys.isEmpty ? '' : modes.keys.first;
  }

  AsrSecretMode modeFor(AsrProfile profile) {
    final name = resolveModeName(profile);
    return modes[name] ?? const AsrSecretMode();
  }

  Set<String> requiredFields(AsrProfile profile) =>
      modeFor(profile).required;

  Set<String> allowedFields(AsrProfile profile) => modeFor(profile).fields;

  bool isComplete(AsrProfile profile, AsrSecretBundle bundle) {
    if (!bundle.isValid) return false;
    final required = requiredFields(profile);
    for (final field in required) {
      if (bundle.field(field).isEmpty) return false;
    }
    return true;
  }
}
