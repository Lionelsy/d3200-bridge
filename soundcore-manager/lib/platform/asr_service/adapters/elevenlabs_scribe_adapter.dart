import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import 'cloud_adapter_support.dart';

/// ElevenLabs Scribe batch adapter (multipart file upload).
///
/// The model id is sent as the mandatory `model_id` form field and supplied
/// by the profile/preset; authentication uses the `xi-api-key` header.
class AsrElevenLabsScribeAdapter implements AsrProviderAdapter {
  const AsrElevenLabsScribeAdapter();

  static const String defaultBaseUrl = 'https://api.elevenlabs.io';
  static const String transcribePath = '/v1/speech-to-text';

  @override
  String get id => AsrProviderIds.elevenLabsScribe;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: true,
    supportsStream: false,
    hasHealthProbe: false,
    fileViaStream: false,
  );

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'default': AsrSecretMode(required: <String>{AsrSecretFields.apiKey}),
    },
    defaultMode: 'default',
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.none;

  Uri buildEndpoint(AsrProfile profile) {
    final uri = resolveRequiredHttpEndpoint(
      profile,
      defaultBaseUrl: defaultBaseUrl,
      defaultPath: transcribePath,
    );
    if (uri == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    return uri;
  }

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
  }) {
    final model = cloudField(profile.model);
    if (model.isEmpty || secret.apiKey.trim().isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    final language = cloudField(profile.language);
    final fields = <String, String>{
      'model_id': model,
      if (language.isNotEmpty) 'language_code': language,
    };
    final payload = buildAsrMultipart(wavBytes: wav16k, fields: fields);
    return AsrBatchRequest(
      method: 'POST',
      uri: buildEndpoint(profile),
      headers: <String, String>{
        'xi-api-key': secret.apiKey,
        'Accept': 'application/json',
      },
      contentType: payload.contentType,
      bodyBytes: payload.bodyBytes,
    );
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status < 200 || status >= 300) {
      throw AsrProviderException(mapCloudHttpStatus(status, body: body));
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['text'] is String) {
        return (decoded['text'] as String).trim();
      }
    } catch (_) {
      // Invalid JSON falls through to the structured invalidRequest error.
    }
    throw const AsrProviderException(
      AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        userMessageKey: AsrErrorKeys.invalidRequest,
      ),
    );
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
