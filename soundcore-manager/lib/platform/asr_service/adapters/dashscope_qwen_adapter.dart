import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import 'cloud_adapter_support.dart';

/// Alibaba DashScope Qwen ASR batch adapter.
///
/// Uses the OpenAI-compatible chat-completions endpoint with one base64 WAV
/// `input_audio` content part. The model id comes from the profile (the preset
/// catalog owns model names).
class AsrDashscopeQwenAsrAdapter implements AsrProviderAdapter {
  const AsrDashscopeQwenAsrAdapter();

  static const String defaultBaseUrl =
      'https://dashscope.aliyuncs.com/compatible-mode/v1';
  static const String chatPath = '/chat/completions';

  @override
  String get id => AsrProviderIds.dashscopeQwenAsr;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: true,
    supportsStream: false,
    maxStreamSeconds: 300,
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
      defaultPath: chatPath,
      appendDefaultPath: true,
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
    final body = <String, Object?>{
      'model': model,
      'messages': <Object?>[
        <String, Object?>{
          'role': 'system',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': ''},
          ],
        },
        <String, Object?>{
          'role': 'user',
          'content': <Object?>[
            <String, Object?>{
              'type': 'input_audio',
              'input_audio': <String, Object?>{
                'data': wavDataUri(wav16k),
              },
            },
          ],
        },
      ],
      'stream': false,
      if (language.isNotEmpty)
        'asr_options': <String, Object?>{'language': language},
    };
    return AsrBatchRequest(
      method: 'POST',
      uri: buildEndpoint(profile),
      headers: <String, String>{
        'Authorization': 'Bearer ${secret.apiKey}',
        'Accept': 'application/json',
      },
      contentType: 'application/json',
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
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
    Map<String, dynamic>? decoded;
    try {
      final raw = jsonDecode(body);
      if (raw is Map<String, dynamic>) decoded = raw;
    } catch (_) {
      decoded = null;
    }
    if (decoded == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    final choices = decoded['choices'];
    if (choices is List && choices.isNotEmpty) {
      final first = choices.first;
      if (first is Map) {
        final message = first['message'];
        if (message is Map) {
          final content = message['content'];
          if (content is String) return content.trim();
          if (content is List) {
            final buffer = StringBuffer();
            for (final part in content) {
              if (part is Map && part['text'] is String) {
                buffer.write(part['text'] as String);
              }
            }
            if (buffer.isNotEmpty) return buffer.toString().trim();
          }
        }
        final text = first['text'];
        if (text is String) return text.trim();
      }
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
