import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_pcm_source.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart' show buildWav16kHeader;
import '../../../state/recording.dart';
import 'openai_adapter.dart' show mapOpenAiHttpError;

/// Built-in native batch adapter for a local `/inference` server.
class AsrInferenceAdapter implements AsrProviderAdapter {
  const AsrInferenceAdapter();

  static const String defaultBaseUrl = 'http://127.0.0.1:8080';

  @override
  String get id => AsrProviderIds.inference;

  @override
  AsrProviderCapabilities get capabilities =>
      const AsrProviderCapabilities(supportsBatch: true, hasHealthProbe: true);

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'none': AsrSecretMode(optional: <String>{AsrSecretFields.apiKey}),
    },
    defaultMode: 'none',
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.health;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    final fields = buildBatchFields(profile, priority: priority);
    final payload = buildAsrMultipart(wavBytes: wav16k, fields: fields);
    return AsrBatchRequest(
      method: 'POST',
      uri: batchUri(profile),
      headers: batchHeaders(profile, secret, priority),
      contentType: payload.contentType,
      bodyBytes: payload.bodyBytes,
    );
  }

  /// URI shared by [buildBatch], [buildStreamingBatch] and
  /// [buildBatchFromMultipart].
  Uri batchUri(AsrProfile profile) {
    final baseUrl = profile.baseUrl.trim().isEmpty
        ? defaultBaseUrl
        : profile.baseUrl;
    final endpoint = AsrEndpoint.tryParse(baseUrl);
    if (endpoint == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    return endpoint.inferenceUri;
  }

  /// Headers shared by every batch-shaped request for [profile].
  Map<String, String> batchHeaders(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrRequestPriority priority,
  ) {
    final headers = <String, String>{};
    if (secret.apiKey.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${secret.apiKey}';
    }
    final localEngineToken = profile
        .optionString(AsrLocalEngineOptions.optionLocalEngineToken)
        ?.trim();
    if (localEngineToken != null && localEngineToken.isNotEmpty) {
      headers[AsrLocalEngineOptions.tokenHeader] = localEngineToken;
    }
    headers[AsrPriorityHeader.name] = AsrPriorityHeader.valueOf(priority);
    return headers;
  }

  /// Multipart text fields shared by [buildBatch] and bounded packaging.
  Map<String, String> buildBatchFields(
    AsrProfile profile, {
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    final language = sanitizeAsrMultipartField(profile.language);
    final isLocalEngine =
        profile.optionString(AsrLocalEngineOptions.optionEngine) ==
        AsrLocalEngineOptions.enginePcm2text;
    final rawContext = isLocalEngine
        ? (profile.options.containsKey(
                    AsrLocalEngineOptions.optionRuntimeRequestContext,
                  )
                ? (profile.optionString(
                        AsrLocalEngineOptions.optionRuntimeRequestContext,
                      ) ??
                      '')
                : AsrLocalEngineOptions.contextOf(profile))
        : '';
    final context = isLocalEngine
        ? AsrLocalEngineOptions.truncateContextToCap(
            sanitizeAsrMultipartField(rawContext),
          )
        : '';
    return <String, String>{
      'response_format': 'json',
      if (language.isNotEmpty) 'language': language,
      if (context.isNotEmpty) 'context': context,
      // Offline local transcription asks the helper for pause-split segments
      // with millisecond offsets. Live/draft requests and every other
      // provider keep the unchanged plain-text contract.
      if (isLocalEngine && priority == AsrRequestPriority.offline)
        'timestamps': '1',
    };
  }

  /// Builds a streaming `/inference` request whose body emits the multipart
  /// prelude, the 44-byte WAV header, PCM chunks from [file] and the epilogue
  /// without materializing the whole body on the main isolate.
  AsrBatchRequest buildStreamingBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required LocalPcm16File file,
    required int wavDataBytes,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    final fields = buildBatchFields(profile, priority: priority);
    final uri = batchUri(profile);
    final headers = batchHeaders(profile, secret, priority);
    final boundary = newAsrMultipartBoundary();
    final prelude = utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n'
      'Content-Type: audio/wav\r\n\r\n',
    );
    final header = buildWav16kHeader(wavDataBytes);
    final firstChunk = Uint8List(prelude.length + header.length)
      ..setRange(0, prelude.length, prelude)
      ..setRange(prelude.length, prelude.length + header.length, header);
    final epilogueBuilder = BytesBuilder(copy: false);
    epilogueBuilder.add(utf8.encode('\r\n'));
    for (final entry in fields.entries) {
      final value = sanitizeAsrMultipartField(entry.value);
      epilogueBuilder.add(
        utf8.encode(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="${entry.key}"\r\n\r\n'
          '$value\r\n',
        ),
      );
    }
    epilogueBuilder.add(utf8.encode('--$boundary--\r\n'));
    final epilogue = epilogueBuilder.takeBytes();
    final contentLength =
        firstChunk.length + wavDataBytes + epilogue.length;
    final body = _InferenceStreamingBody(
      file: file,
      firstChunk: firstChunk,
      epilogue: epilogue,
      wavDataBytes: wavDataBytes,
      contentLength: contentLength,
    );
    return AsrBatchRequest(
      method: 'POST',
      uri: uri,
      headers: headers,
      contentType: 'multipart/form-data; boundary=$boundary',
      bodyBytes: Uint8List(0),
      streamingBody: body,
    );
  }

  /// Attaches headers/URI to an already packaged multipart body.
  AsrBatchRequest buildBatchFromMultipart(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required String boundary,
    required Uint8List bodyBytes,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    return AsrBatchRequest(
      method: 'POST',
      uri: batchUri(profile),
      headers: batchHeaders(profile, secret, priority),
      contentType: 'multipart/form-data; boundary=$boundary',
      bodyBytes: bodyBytes,
    );
  }

  /// Parses the optional `segments` array returned by the local helper when
  /// `timestamps=1` was requested. Missing or malformed payloads degrade to an
  /// empty list so callers can fall back to plain text.
  List<TranscriptSegment> parseSegments(String body) => _decodeReply(body).segments;

  /// Parses one batch `/inference` reply into text, segments and completion
  /// metadata with a single JSON decode.
  ///
  /// Non-2xx statuses map through [mapOpenAiHttpError]. A JSON object with a
  /// string `text` yields the trimmed text; every other body falls back to the
  /// trimmed raw text. `truncated` is true only for a JSON boolean `true`, and
  /// `notice` is kept only when it is a non-empty string after trimming.
  AsrInferenceReply parseBatchReply(
    int statusCode,
    Map<String, String> headers,
    String body,
  ) {
    if (statusCode < 200 || statusCode >= 300) {
      throw AsrProviderException(
        mapOpenAiHttpError(status: statusCode, body: body),
      );
    }
    return _decodeReply(body);
  }

  static AsrInferenceReply _decodeReply(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final rawText = decoded['text'];
        final text = rawText is String ? rawText.trim() : body.trim();
        final rawNotice = decoded['notice'];
        final trimmedNotice = rawNotice is String ? rawNotice.trim() : null;
        return AsrInferenceReply(
          text: text,
          segments: decoded['segments'] is List
              ? List<TranscriptSegment>.unmodifiable(
                  TranscriptSegment.decodeList(decoded['segments']),
                )
              : const <TranscriptSegment>[],
          truncated: decoded['truncated'] == true,
          notice: trimmedNotice == null || trimmedNotice.isEmpty
              ? null
              : trimmedNotice,
        );
      }
    } catch (_) {
      // Tolerate plain text responses.
    }
    return AsrInferenceReply(text: body.trim());
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) => parseBatchReply(status, headers, body).text;

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) {
    throw const AsrProviderException(
      AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        userMessageKey: AsrErrorKeys.invalidRequest,
      ),
    );
  }
}

/// Structured result of one batch `/inference` reply.
///
/// [text] is always populated; [segments], [truncated] and [notice] describe
/// the optional timestamped and completion metadata the local engine returns.
class AsrInferenceReply {
  const AsrInferenceReply({
    required this.text,
    this.segments = const <TranscriptSegment>[],
    this.truncated = false,
    this.notice,
  });

  final String text;
  final List<TranscriptSegment> segments;
  final bool truncated;
  final String? notice;
}

class _InferenceStreamingBody implements AsrStreamingBody {
  _InferenceStreamingBody({
    required this.file,
    required this.firstChunk,
    required this.epilogue,
    required this.wavDataBytes,
    required this.contentLength,
  });

  final LocalPcm16File file;
  final Uint8List firstChunk;
  final Uint8List epilogue;
  final int wavDataBytes;

  @override
  final int contentLength;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    final source = await file.open();
    return _InferenceStreamingAttempt(
      source: source,
      firstChunk: firstChunk,
      epilogue: epilogue,
      wavDataBytes: wavDataBytes,
    );
  }
}

class _InferenceStreamingAttempt implements AsrStreamingBodyAttempt {
  _InferenceStreamingAttempt({
    required this.source,
    required this.firstChunk,
    required this.epilogue,
    required this.wavDataBytes,
  }) : remaining = wavDataBytes;

  static const int maxChunkBytes = 65536;

  final LocalPcm16Source source;
  final Uint8List firstChunk;
  final Uint8List epilogue;
  final int wavDataBytes;
  int remaining;
  bool _sentFirst = false;
  bool _sentEpilogue = false;
  bool _closed = false;

  @override
  Future<List<int>?> next() async {
    if (_closed) return null;
    if (!_sentFirst) {
      _sentFirst = true;
      return firstChunk;
    }
    if (remaining > 0) {
      final want = math.min(maxChunkBytes, remaining);
      final chunk = await source.read(maxBytes: want);
      if (chunk == null || chunk.isEmpty) return null;
      if (chunk.length > remaining) {
        final usable = Uint8List.sublistView(chunk, 0, remaining);
        remaining = 0;
        return usable;
      }
      remaining -= chunk.length;
      return chunk;
    }
    if (!_sentEpilogue) {
      _sentEpilogue = true;
      return epilogue;
    }
    return null;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await source.close();
  }
}
