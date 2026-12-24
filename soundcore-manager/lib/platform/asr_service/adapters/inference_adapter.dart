import 'dart:convert';
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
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
    final fields = <String, String>{
      'response_format': 'json',
      if (language.isNotEmpty) 'language': language,
      if (context.isNotEmpty) 'context': context,
      // Offline local transcription asks the helper for pause-split segments
      // with millisecond offsets. Live/draft requests and every other
      // provider keep the unchanged plain-text contract.
      if (isLocalEngine && priority == AsrRequestPriority.offline)
        'timestamps': '1',
    };
    final payload = buildAsrMultipart(wavBytes: wav16k, fields: fields);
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
    return AsrBatchRequest(
      method: 'POST',
      uri: endpoint.inferenceUri,
      headers: headers,
      contentType: payload.contentType,
      bodyBytes: payload.bodyBytes,
    );
  }

  /// Parses the optional `segments` array returned by the local helper when
  /// `timestamps=1` was requested. Missing or malformed payloads degrade to an
  /// empty list so callers can fall back to plain text.
  List<TranscriptSegment> parseSegments(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['segments'] is List) {
        return TranscriptSegment.decodeList(decoded['segments']);
      }
    } catch (_) {
      // Plain text or malformed JSON: no segments.
    }
    return const <TranscriptSegment>[];
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status < 200 || status >= 300) {
      throw AsrProviderException(
        mapOpenAiHttpError(status: status, body: body),
      );
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['text'] is String) {
        return (decoded['text'] as String).trim();
      }
    } catch (_) {
      // Tolerate plain text responses.
    }
    return body.trim();
  }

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
