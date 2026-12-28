import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../state/hotword_store.dart';
import 'asr_profile.dart';
import 'asr_secret_bundle.dart';
import 'transcription_model_catalog.dart';

/// What the outer service should do before declaring a profile ready.
///
/// `none` means zero network requests: credentials complete is enough.
enum AsrPreparationPlan { healthAndModels, health, none }

/// Stable error categories shared by every provider adapter.
enum AsrProviderErrorKind {
  auth,
  notEnabled,
  quota,
  invalidRequest,
  network,
  timeout,
  server,
  emptyAudio,
  unknown,
}

/// Request scheduling priority for the local inference helper.
///
/// `live` carries realtime formal segments and stop flush, `draft` carries
/// discardable live previews, and `offline` carries offline library
/// transcription. Omitted headers are treated as `offline` by the helper.
enum AsrRequestPriority { live, draft, offline }

/// Wire contract for the local helper's scheduling priority header.
abstract final class AsrPriorityHeader {
  static const String name = 'X-D3200-Priority';
  static const String live = 'live';
  static const String draft = 'draft';
  static const String offline = 'offline';

  static String valueOf(AsrRequestPriority priority) {
    switch (priority) {
      case AsrRequestPriority.live:
        return live;
      case AsrRequestPriority.draft:
        return draft;
      case AsrRequestPriority.offline:
        return offline;
    }
  }
}

/// Option keys, wire values and defaults for the built-in local engine
/// profile (`p_local_engine`, provider `inference`, `options.engine=pcm2text`).
abstract final class AsrLocalEngineOptions {
  static const String profileId = 'p_local_engine';
  static const String optionEngine = 'engine';
  static const String enginePcm2text = 'pcm2text';
  static const String optionModelId = 'modelId';
  static const String optionIdleTimeoutSeconds = 'idleTimeoutSeconds';
  static const String optionMirrorUrl = 'mirrorUrl';

  /// Preferred download source (`auto`, `modelscope`, `huggingface`, `mirror`).
  static const String optionDownloadSource = 'downloadSource';

  /// Optional dedicated catalog model id used for offline whole-file
  /// transcription of saved recordings. Absent or empty follows [optionModelId].
  static const String optionOfflineModelId = 'offlineModelId';

  /// Optional hotword/context hint for Qwen3-ASR models, sent as the
  /// multipart `context` field per request. Other model families ignore it;
  /// the settings UI hides the input when the selected model's
  /// `supportsContext` is false.
  static const String optionContext = 'context';

  /// Maximum accepted context size in UTF-8 bytes (matches the helper's
  /// ServerLimits.maxContextBytes).
  static const int maxContextBytes = 2048;

  /// In-memory-only runtime key carrying the per-spawn engine token. It is
  /// attached to a runtime profile copy and must never be persisted or logged.
  static const String optionLocalEngineToken = 'localEngineToken';

  /// In-memory-only runtime option carrying the exact per-request context
  /// composed by a live take (hotwords + manual context + previous tail). It
  /// must never be persisted.
  static const String optionRuntimeRequestContext = 'runtimeRequestContext';
  static const String tokenHeader = 'X-D3200-Token';

  static const int defaultIdleTimeoutSeconds = 120;
  static const int minIdleTimeoutSeconds = 30;
  static const int maxIdleTimeoutSeconds = 1800;

  static String modelIdOf(AsrProfile profile) {
    final raw = profile.optionString(optionModelId)?.trim();
    if (raw == null || raw.isEmpty) {
      return TranscriptionModelCatalog.defaultModelId;
    }
    return raw;
  }

  static TranscriptionModelDownloadSource downloadSourceOf(AsrProfile profile) {
    final raw = profile.optionString(optionDownloadSource)?.trim();
    if (raw != null && raw.isNotEmpty) {
      return TranscriptionModelDownloadSource.parse(raw);
    }
    final mirror = profile.optionString(optionMirrorUrl)?.trim();
    if (mirror != null && mirror.isNotEmpty) {
      return TranscriptionModelDownloadSource.customMirror;
    }
    return TranscriptionModelDownloadSource.auto;
  }

  /// Dedicated model id for offline whole-file transcription, or null when
  /// offline transcription follows the primary [modelIdOf].
  static String? offlineModelIdOf(AsrProfile profile) {
    final raw = profile.optionString(optionOfflineModelId)?.trim();
    if (raw == null || raw.isEmpty) return null;
    if (raw == modelIdOf(profile)) return null;
    return raw;
  }

  /// Effective model id used for offline whole-file transcription.
  static String effectiveOfflineModelIdOf(AsrProfile profile) =>
      offlineModelIdOf(profile) ?? modelIdOf(profile);

  static bool supportsContext(AsrProfile profile) {
    final model = TranscriptionModelCatalog.byId(modelIdOf(profile));
    return model?.supportsContext ?? false;
  }

  /// Truncate [value] to at most [maxContextBytes] UTF-8 bytes without
  /// splitting a code point.
  static String truncateContextToCap(String value) {
    if (utf8.encode(value).length <= maxContextBytes) return value;
    final buffer = StringBuffer();
    var bytes = 0;
    for (final rune in value.runes) {
      final char = String.fromCharCode(rune);
      final length = utf8.encode(char).length;
      if (bytes + length > maxContextBytes) break;
      buffer.write(char);
      bytes += length;
    }
    return buffer.toString();
  }

  /// Effective per-request context for this profile: the enabled custom
  /// hotword dictionary merged with the trimmed manual context option,
  /// empty unless the selected model supports context, strictly capped to the
  /// wire limit.
  static String contextOf(AsrProfile profile) {
    if (!supportsContext(profile)) return '';
    final raw = profile.optionString(optionContext)?.trim() ?? '';
    final budget = composeHotwordContext(
      HotwordStore.currentEntries,
      manualContext: raw,
      maxBytes: maxContextBytes,
    );
    return truncateContextToCap(budget.context);
  }
}

/// ARB keys used by [AsrProviderError.userMessageKey].
///
/// Adapters never embed user-visible copy or raw server response bodies.
class AsrErrorKeys {
  AsrErrorKeys._();

  static const String auth = 'settingsAsrErrorAuth';
  static const String notEnabled = 'settingsAsrErrorNotEnabled';
  static const String quota = 'settingsAsrErrorQuota';
  static const String invalidRequest = 'settingsAsrErrorInvalidRequest';
  static const String network = 'settingsAsrErrorNetwork';
  static const String timeout = 'settingsAsrErrorTimeout';
  static const String server = 'settingsAsrErrorServer';
  static const String emptyAudio = 'settingsAsrErrorEmptyAudio';
  static const String unknown = 'settingsAsrErrorUnknown';
  static const String clockSkew = 'settingsAsrErrorClockSkew';
  static const String invalidAudioFormat = 'settingsAsrErrorInvalidAudio';
  static const String keepAudioContinuous = 'settingsAsrErrorKeepAudio';
  static const String audioTooLong = 'settingsAsrErrorAudioTooLong';
  static const String audioTooShort = 'settingsAsrErrorAudioTooShort';
  static const String idleTimeout = 'settingsAsrErrorIdleTimeout';
  static const String chunkTooLarge = 'settingsAsrErrorChunkTooLarge';
  static const String providerNotConfigured = 'settingsAsrErrorNotConfigured';
  static const String localFileNotSupported =
      'settingsAsrErrorFileNotSupported';
  static const String localModelMissing = 'settingsAsrErrorLocalModelMissing';
  static const String localEngineUnavailable =
      'settingsAsrErrorLocalEngineUnavailable';
  static const String localEngineStartFailed =
      'settingsAsrErrorLocalEngineStartFailed';
  static const String localEngineNotReady =
      'settingsAsrErrorLocalEngineNotReady';
  static const String localTranscriptionIncomplete =
      'settingsAsrErrorLocalTranscriptionIncomplete';
}

/// Structured adapter error. User-visible text comes from ARB via
/// [userMessageKey]; [providerCode] is kept only for matching/tests/logs.
@immutable
class AsrProviderError implements Exception {
  const AsrProviderError({
    required this.kind,
    this.httpStatus,
    this.providerCode,
    required this.userMessageKey,
    this.retryable = false,
  });

  final AsrProviderErrorKind kind;
  final int? httpStatus;
  final String? providerCode;
  final String userMessageKey;
  final bool retryable;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.name,
    'httpStatus': httpStatus,
    'providerCode': providerCode,
    'userMessageKey': userMessageKey,
    'retryable': retryable,
  };

  @override
  bool operator ==(Object other) =>
      other is AsrProviderError &&
      other.kind == kind &&
      other.httpStatus == httpStatus &&
      other.providerCode == providerCode &&
      other.userMessageKey == userMessageKey &&
      other.retryable == retryable;

  @override
  int get hashCode =>
      Object.hash(kind, httpStatus, providerCode, userMessageKey, retryable);

  @override
  String toString() =>
      'AsrProviderError(kind: ${kind.name}, httpStatus: $httpStatus, '
      'providerCode: $providerCode, userMessageKey: $userMessageKey, '
      'retryable: $retryable)';
}

/// Thrown by adapter methods that report a structured [AsrProviderError].
class AsrProviderException implements Exception {
  const AsrProviderException(this.error);

  final AsrProviderError error;

  @override
  String toString() => 'AsrProviderException($error)';
}

/// Adapter capabilities used by the Hub/service for UI hints and scheduling.
@immutable
class AsrProviderCapabilities {
  const AsrProviderCapabilities({
    this.supportsBatch = false,
    this.supportsStream = false,
    this.maxStreamSeconds,
    this.hasHealthProbe = false,
    this.fileViaStream = false,
    this.requiresBaseUrl = false,
  });

  final bool supportsBatch;
  final bool supportsStream;
  final int? maxStreamSeconds;
  final bool hasHealthProbe;
  final bool fileViaStream;

  /// Whether the provider has no default endpoint (for example a
  /// workspace-specific URL); an empty `baseUrl` is then unconfigured.
  final bool requiresBaseUrl;
}

/// One streaming request body: an exact [contentLength] produced lazily by
/// repeated [AsrStreamingBodyAttempt.next] calls on the main isolate.
abstract interface class AsrStreamingBody {
  int get contentLength;

  Future<AsrStreamingBodyAttempt> open();
}

/// One opened attempt of an [AsrStreamingBody]; [next] returns null at EOF.
abstract interface class AsrStreamingBodyAttempt {
  Future<List<int>?> next();

  Future<void> close();
}

/// The sole input to the generic HTTP transport batch path.
@immutable
class AsrBatchRequest {
  AsrBatchRequest({
    required this.method,
    required this.uri,
    Map<String, String> headers = const <String, String>{},
    this.contentType,
    required Uint8List bodyBytes,
    this.streamingBody,
  }) : assert(
         streamingBody == null || bodyBytes.isEmpty,
         'a streaming request must not also carry materialized body bytes',
       ),
       headers = Map<String, String>.unmodifiable(headers),
       bodyBytes = Uint8List.fromList(bodyBytes);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? contentType;
  final Uint8List bodyBytes;

  /// Optional lazy body used instead of [bodyBytes].
  final AsrStreamingBody? streamingBody;

  int get contentLength => streamingBody?.contentLength ?? bodyBytes.length;
}

/// Stream event emitted by [AsrStreamSession.events].
enum AsrStreamEventType { partial, finalText, error, ready }

@immutable
class AsrStreamEvent {
  const AsrStreamEvent.partial(this.text)
    : type = AsrStreamEventType.partial,
      error = null;
  const AsrStreamEvent.finalText(this.text)
    : type = AsrStreamEventType.finalText,
      error = null;
  const AsrStreamEvent.error(this.error)
    : type = AsrStreamEventType.error,
      text = null;
  const AsrStreamEvent.ready()
    : type = AsrStreamEventType.ready,
      text = null,
      error = null;

  final AsrStreamEventType type;
  final String? text;
  final AsrProviderError? error;
}

/// Callback sink handed to [AsrProviderAdapter.openStream].
///
/// Adapters invoke these callbacks and also mirror them onto
/// [AsrStreamSession.events].
class AsrStreamOutput {
  const AsrStreamOutput({
    this.onPartial,
    this.onFinal,
    this.onError,
    this.onReady,
  });

  final void Function(String text)? onPartial;
  final void Function(String text)? onFinal;
  final void Function(AsrProviderError error)? onError;
  final void Function()? onReady;
}

/// One streaming recognition session. Input chunks are 16 kHz mono PCM16;
/// frame slicing is the adapter's responsibility. Reconnect ladders, final
/// timeouts, throttling and queue limits stay in the outer service.
abstract interface class AsrStreamSession {
  Stream<AsrStreamEvent> get events;

  void sendPcm16(Uint8List chunk);

  Future<void> close();
}

/// Optional immediate-cancellation capability for adapters whose graceful
/// [AsrStreamSession.close] waits for a server final frame. [cancel] tears the
/// connection down without waiting and without emitting a final transcript.
abstract interface class AsrCancellableStreamSession
    implements AsrStreamSession {
  Future<void> cancel();
}

/// Protocol implementation for one provider id. Implementations must be
/// stateless: each session is built from profile + secret bundle.
abstract interface class AsrProviderAdapter {
  String get id;

  AsrProviderCapabilities get capabilities;

  AsrSecretSchema get secretSchema;

  AsrPreparationPlan plan(AsrProfile profile);

  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  });

  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  );

  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  );
}

/// Multipart builder shared by the built-in adapters.
///
/// Produces the exact same bytes as the historical transport helper for the
/// same boundary and field order (`file` first, then fields in insertion
/// order, CRLF text framing, `chunk.wav` / `audio/wav`).
@immutable
class AsrMultipartPayload {
  const AsrMultipartPayload({
    required this.boundary,
    required this.contentType,
    required this.bodyBytes,
  });

  final String boundary;
  final String contentType;
  final Uint8List bodyBytes;
}

/// A fixed-length (46 char) multipart boundary: `----anker-asr-` plus 32 hex
/// characters. The stable length lets callers compute exact Content-Length
/// values for streamed bodies.
String newAsrMultipartBoundary() {
  final random = Random();
  final buffer = StringBuffer('----anker-asr-');
  for (var i = 0; i < 16; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

AsrMultipartPayload buildAsrMultipart({
  required List<int> wavBytes,
  required Map<String, String> fields,
  String? boundary,
}) {
  final actualBoundary = boundary ?? newAsrMultipartBoundary();
  final builder = BytesBuilder(copy: false);
  void text(String value) => builder.add(utf8.encode(value));
  text('--$actualBoundary\r\n');
  text('Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n');
  text('Content-Type: audio/wav\r\n\r\n');
  builder.add(wavBytes);
  text('\r\n');
  for (final entry in fields.entries) {
    text('--$actualBoundary\r\n');
    text('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
    text('${sanitizeAsrMultipartField(entry.value)}\r\n');
  }
  text('--$actualBoundary--\r\n');
  return AsrMultipartPayload(
    boundary: actualBoundary,
    contentType: 'multipart/form-data; boundary=$actualBoundary',
    bodyBytes: builder.takeBytes(),
  );
}

/// Strips CR/LF from text field values so they cannot inject multipart parts.
String sanitizeAsrMultipartField(String value) =>
    value.replaceAll(RegExp(r'[\r\n]'), ' ').trim();

/// Limits server-supplied error codes to a short log-safe ASCII token so a
/// malicious or verbose body cannot smuggle secrets/newlines into logs.
String? sanitizeAsrProviderCode(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  final buffer = StringBuffer();
  for (final unit in text.codeUnits) {
    final allowed =
        (unit >= 0x30 && unit <= 0x39) ||
        (unit >= 0x41 && unit <= 0x5a) ||
        (unit >= 0x61 && unit <= 0x7a) ||
        unit == 0x5f ||
        unit == 0x2d ||
        unit == 0x2e ||
        unit == 0x3a;
    if (allowed) buffer.writeCharCode(unit);
    if (buffer.length >= 64) break;
  }
  final clean = buffer.toString();
  return clean.isEmpty ? null : clean;
}
