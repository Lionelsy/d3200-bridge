import 'package:flutter/foundation.dart';

import '../l10n/app_l10n.dart';

/// How the App talks to a user-configured ASR service.
///
/// The ASR client is a pure network client: it never spawns a child process
/// and never resolves a server's model files or runtime tree. The optional
/// built-in local engine is supervised separately and exposes only a loopback
/// endpoint.
enum AsrMode {
  /// Probe the service and use WebSocket streaming when available, falling back
  /// to batch HTTP only at a take boundary.
  auto,

  /// WebSocket `/v1/stream` only.
  stream,

  /// Multipart batch `/v1/audio/transcriptions` only.
  batch;

  String get wireName => switch (this) {
    AsrMode.auto => 'auto',
    AsrMode.stream => 'stream',
    AsrMode.batch => 'batch',
  };

  String get label => switch (this) {
    AsrMode.auto => AppL10n.current.asrConfigModeAuto,
    AsrMode.stream => AppL10n.current.asrConfigModeStream,
    AsrMode.batch => AppL10n.current.asrConfigModeBatch,
  };

  static AsrMode parse(Object? raw) {
    if (raw is! String) return AsrMode.auto;
    return switch (raw.trim().toLowerCase()) {
      'stream' => AsrMode.stream,
      'batch' => AsrMode.batch,
      _ => AsrMode.auto,
    };
  }
}

/// Wire protocol spoken to the user-configured ASR service.
///
/// [openAi] keeps the OpenAI-compatible `/v1/audio/transcriptions` and
/// `/v1/stream` contract. [inference] uses the native `/inference` batch
/// endpoint (plus `/health` for probing) and never opens a WebSocket.
enum AsrApiProtocol {
  /// OpenAI-compatible endpoints: `/v1/audio/transcriptions`, `/v1/stream`.
  openAi,

  /// Native `/inference` multipart upload with `/health`-only probing.
  inference;

  String get wireName => switch (this) {
    AsrApiProtocol.openAi => 'openai',
    AsrApiProtocol.inference => 'inference',
  };

  String get label => switch (this) {
    AsrApiProtocol.openAi => AppL10n.current.asrConfigProtocolOpenAi,
    AsrApiProtocol.inference => AppL10n.current.asrConfigProtocolInference,
  };

  /// Fail-closed: only `inference` (trimmed, case-insensitive) selects the
  /// native protocol; every other value falls back to [openAi].
  static AsrApiProtocol parse(Object? raw) {
    if (raw is! String) return AsrApiProtocol.openAi;
    return raw.trim().toLowerCase() == 'inference'
        ? AsrApiProtocol.inference
        : AsrApiProtocol.openAi;
  }
}

/// Persisted ASR client configuration.
///
/// Deliberately contains no secret: the API key lives in the Keychain, in a
/// 0600 file inside the App container when the Keychain is unavailable, or in
/// process memory as the last resort. It is referenced only by [apiKeyRef], so
/// `asr_settings.json` never holds plaintext credentials.
@immutable
class AsrSettings {
  const AsrSettings({
    this.enabled = false,
    this.baseUrl = '',
    this.apiKeyRef,
    this.model = '',
    this.language = '',
    this.mode = AsrMode.auto,
    this.protocol = AsrApiProtocol.openAi,
    this.chunkSeconds = defaultChunkSeconds,
    this.timeoutMs = defaultTimeoutMs,
  });

  static const int defaultChunkSeconds = 6;
  static const int defaultTimeoutMs = 15000;

  /// Accepted ranges. [copyWith], [toJson] and [fromJson] clamp to these; the
  /// settings page rejects out-of-range input before saving so the user never
  /// sees a silently rewritten value.
  static const int minChunkSeconds = 1;
  static const int maxChunkSeconds = 60;
  static const int minTimeoutMs = 1000;
  static const int maxTimeoutMs = 120000;

  /// Backend identifiers persisted in [apiKeyRef].
  static const String apiKeyRefKeychain = 'keychain';

  /// App-container 0600 file fallback for ad-hoc/sandbox builds whose Data
  /// Protection Keychain returns -34018.
  static const String apiKeyRefFile = 'file0600';

  /// In-memory only, last resort when even the container file is unwritable.
  /// Never survives a restart.
  static const String apiKeyRefMemory = 'memory';

  /// Whether live transcription is enabled. Only honoured when [baseUrl] is a
  /// valid endpoint; an unconfigured service keeps the switch greyed out.
  final bool enabled;

  /// User-entered service root, e.g. `http://127.0.0.1:8390`.
  /// Empty means "not configured" and turns the feature off.
  final String baseUrl;

  /// Where the API key is stored: [apiKeyRefKeychain], [apiKeyRefMemory], or
  /// null when the server is used anonymously.
  final String? apiKeyRef;

  /// Optional model name passed to the server. Empty keeps the server default.
  final String model;

  /// Optional language hint. Empty lets the server auto-detect.
  final String language;

  final AsrMode mode;

  /// Wire protocol: OpenAI-compatible (default) or native `/inference`.
  final AsrApiProtocol protocol;

  /// Batch chunk length in seconds (1–60).
  final int chunkSeconds;

  /// Per-request timeout in milliseconds (1 s–120 s).
  final int timeoutMs;

  bool get hasBaseUrl => normalizedAsrBaseUrl(baseUrl) != null;

  Duration get timeout => Duration(milliseconds: timeoutMs);

  static const Object _unset = Object();

  /// [apiKeyRef] uses a sentinel so `copyWith(apiKeyRef: null)` really clears
  /// it (a plain nullable parameter could not distinguish “unset” from “clear”).
  AsrSettings copyWith({
    bool? enabled,
    String? baseUrl,
    Object? apiKeyRef = _unset,
    String? model,
    String? language,
    AsrMode? mode,
    AsrApiProtocol? protocol,
    int? chunkSeconds,
    int? timeoutMs,
  }) {
    return AsrSettings(
      enabled: enabled ?? this.enabled,
      baseUrl: baseUrl ?? this.baseUrl,
      apiKeyRef: identical(apiKeyRef, _unset)
          ? this.apiKeyRef
          : apiKeyRef as String?,
      model: model ?? this.model,
      language: language ?? this.language,
      mode: mode ?? this.mode,
      protocol: protocol ?? this.protocol,
      chunkSeconds: (chunkSeconds ?? this.chunkSeconds).clamp(
        minChunkSeconds,
        maxChunkSeconds,
      ),
      timeoutMs: (timeoutMs ?? this.timeoutMs).clamp(
        minTimeoutMs,
        maxTimeoutMs,
      ),
    );
  }

  /// Only known fields are emitted; unknown keys in an old file are ignored on
  /// load (and dropped on the next save), never interpreted.
  Map<String, Object?> toJson() {
    return <String, Object?>{
      if (enabled) 'enabled': true,
      if (baseUrl.trim().isNotEmpty) 'baseUrl': baseUrl.trim(),
      if (apiKeyRef != null && apiKeyRef!.isNotEmpty) 'apiKeyRef': apiKeyRef,
      if (model.trim().isNotEmpty) 'model': model.trim(),
      if (language.trim().isNotEmpty) 'language': language.trim(),
      'mode': mode.wireName,
      'protocol': protocol.wireName,
      'chunkSeconds': chunkSeconds.clamp(minChunkSeconds, maxChunkSeconds),
      'timeoutMs': timeoutMs.clamp(minTimeoutMs, maxTimeoutMs),
    };
  }

  /// Fail-closed parser: a malformed field falls back to its documented
  /// default instead of making the whole feature throw.
  static AsrSettings fromJson(Object? decoded) {
    if (decoded is! Map) return const AsrSettings();
    String stringValue(String key) {
      final value = decoded[key];
      return value is String ? value.trim() : '';
    }

    final rawChunk = decoded['chunkSeconds'];
    final rawTimeout = decoded['timeoutMs'];
    final ref = decoded['apiKeyRef'];
    return AsrSettings(
      enabled: decoded['enabled'] == true,
      baseUrl: stringValue('baseUrl'),
      apiKeyRef: ref is String && ref.trim().isNotEmpty ? ref.trim() : null,
      model: stringValue('model'),
      language: stringValue('language'),
      mode: AsrMode.parse(decoded['mode']),
      protocol: AsrApiProtocol.parse(decoded['protocol']),
      chunkSeconds: (rawChunk is int ? rawChunk : defaultChunkSeconds).clamp(
        minChunkSeconds,
        maxChunkSeconds,
      ),
      timeoutMs: (rawTimeout is int ? rawTimeout : defaultTimeoutMs).clamp(
        minTimeoutMs,
        maxTimeoutMs,
      ),
    );
  }

  @override
  bool operator ==(Object other) {
    return other is AsrSettings &&
        other.enabled == enabled &&
        other.baseUrl == baseUrl &&
        other.apiKeyRef == apiKeyRef &&
        other.model == model &&
        other.language == language &&
        other.mode == mode &&
        other.protocol == protocol &&
        other.chunkSeconds == chunkSeconds &&
        other.timeoutMs == timeoutMs;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    baseUrl,
    apiKeyRef,
    model,
    language,
    mode,
    protocol,
    chunkSeconds,
    timeoutMs,
  );
}

/// Normalizes a user-entered service root.
///
/// Only `http`, `https`, `ws` and `wss` are accepted. Credentials in the URL,
/// query strings and fragments are rejected: authentication is Bearer-header
/// only and a query string would put the key somewhere logs can capture.
/// Trailing slashes are removed so endpoint derivation is unambiguous.
String? normalizedAsrBaseUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' &&
      scheme != 'https' &&
      scheme != 'ws' &&
      scheme != 'wss') {
    return null;
  }
  if (uri.host.isEmpty) return null;
  if (uri.userInfo.isNotEmpty) return null;
  if (uri.hasQuery || uri.hasFragment) return null;
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return uri.replace(scheme: scheme, path: path).toString();
}

/// Derived HTTP/WS roots and endpoint URLs for one configured service.
@immutable
class AsrEndpoint {
  const AsrEndpoint._({required this.httpBase, required this.wsBase});

  /// Parses [raw], or returns null when the URL is invalid.
  static AsrEndpoint? tryParse(String raw) {
    final normalized = normalizedAsrBaseUrl(raw);
    if (normalized == null) return null;
    final uri = Uri.parse(normalized);
    final httpScheme = switch (uri.scheme) {
      'ws' => 'http',
      'wss' => 'https',
      _ => uri.scheme,
    };
    final wsScheme = switch (uri.scheme) {
      'http' => 'ws',
      'https' => 'wss',
      _ => uri.scheme,
    };
    return AsrEndpoint._(
      httpBase: uri.replace(scheme: httpScheme).toString(),
      wsBase: uri.replace(scheme: wsScheme).toString(),
    );
  }

  /// e.g. `http://127.0.0.1:8390` (derived from `ws://` when needed).
  final String httpBase;

  /// e.g. `ws://127.0.0.1:8390` (derived from `http://` when needed).
  final String wsBase;

  Uri get healthUri => Uri.parse('$httpBase/health');
  Uri get modelsUri => Uri.parse('$httpBase/v1/models');
  Uri get transcriptionsUri => Uri.parse('$httpBase/v1/audio/transcriptions');

  /// Native batch endpoint, e.g. `http://127.0.0.1:8080/inference`.
  Uri get inferenceUri => Uri.parse('$httpBase/inference');

  /// Batch upload endpoint for [protocol]; [transcriptionsUri] stays the
  /// default for [AsrApiProtocol.openAi].
  Uri batchUriFor(AsrApiProtocol protocol) =>
      protocol == AsrApiProtocol.inference ? inferenceUri : transcriptionsUri;

  /// `/v1/stream?model=…&language=…&sample_rate=48000`.
  ///
  /// The audio contract is fixed at 48 kHz PCM16 mono; the App never resamples
  /// for the WebSocket path. Empty model/language are omitted so the server
  /// keeps its own defaults.
  Uri streamUri({required String model, required String language}) {
    final query = <String, String>{'sample_rate': '48000'};
    final trimmedModel = model.trim();
    if (trimmedModel.isNotEmpty) query['model'] = trimmedModel;
    final trimmedLanguage = language.trim();
    if (trimmedLanguage.isNotEmpty) query['language'] = trimmedLanguage;
    return Uri.parse('$wsBase/v1/stream').replace(queryParameters: query);
  }
}
