import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_provider_registry.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/inference_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/openai_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_iat_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_lfasr_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  AsrProfile profile({
    String id = 'p_abc12345',
    String provider = AsrProviderIds.openAi,
    String baseUrl = '',
    String model = '',
    String language = '',
    Map<String, Object?> options = const <String, Object?>{},
  }) => AsrProfile(
    id: id,
    label: provider,
    provider: provider,
    baseUrl: baseUrl,
    model: model,
    language: language,
    options: options,
  );

  group('registry and built-in metadata', () {
    test('registers all built-ins with expected plans', () {
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.openAi),
        isA<AsrOpenAiAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.inference),
        isA<AsrInferenceAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.doubaoStream),
        isA<AsrDoubaoAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.xfyunIat),
        isA<AsrXfyunIatAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.xfyunLfasr),
        isA<AsrXfyunLfasrAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.xfyunRtasr)?.id,
        AsrProviderIds.xfyunRtasr,
      );
      for (final removed in const <String>[
        'dashscopeParaformer',
        'dashscopeQwenAsr',
        'deepgramNova',
        'elevenLabsScribe',
        'togetherRealtime',
      ]) {
        expect(AsrProviderRegistry.byId(removed), isNull, reason: removed);
      }
      expect(AsrProviderRegistry.all, hasLength(6));
      expect(
        const AsrOpenAiAdapter().plan(profile()),
        AsrPreparationPlan.healthAndModels,
      );
      expect(
        const AsrInferenceAdapter().plan(
          profile(provider: AsrProviderIds.inference),
        ),
        AsrPreparationPlan.health,
      );
      expect(
        const AsrDoubaoAdapter().plan(
          profile(provider: AsrProviderIds.doubaoStream),
        ),
        AsrPreparationPlan.none,
      );
      expect(
        const AsrXfyunIatAdapter().plan(
          profile(provider: AsrProviderIds.xfyunIat),
        ),
        AsrPreparationPlan.none,
      );
      expect(
        const AsrXfyunLfasrAdapter().plan(
          profile(provider: AsrProviderIds.xfyunLfasr),
        ),
        AsrPreparationPlan.none,
      );
      expect(
        AsrProviderRegistry.requireAdapter(AsrProviderIds.openAi).id,
        AsrProviderIds.openAi,
      );
      expect(
        () => AsrProviderRegistry.requireAdapter('missing'),
        throwsA(isA<AsrProviderException>()),
      );
    });

    test(
      'plan=none adapters make zero network requests during planning',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final profiles = <AsrProfile>[
          profile(
            provider: AsrProviderIds.doubaoStream,
            baseUrl: server.baseUrl,
          ),
          profile(provider: AsrProviderIds.xfyunIat, baseUrl: server.baseUrl),
          profile(provider: AsrProviderIds.xfyunLfasr, baseUrl: server.baseUrl),
          profile(provider: AsrProviderIds.xfyunRtasr, baseUrl: server.baseUrl),
        ];
        for (final item in profiles) {
          final adapter = AsrProviderRegistry.requireAdapter(item.provider);
          expect(
            adapter.plan(item),
            AsrPreparationPlan.none,
            reason: item.provider,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          server.requests,
          isEmpty,
          reason: 'plan=none must not issue health/models/auth requests',
        );
      },
    );

    test('secret schemas declare required credential fields', () {
      final openAi = const AsrOpenAiAdapter().secretSchema;
      expect(openAi.defaultMode, 'apiKey');
      expect(openAi.requiredFields(profile()), {AsrSecretFields.apiKey});

      final inference = const AsrInferenceAdapter().secretSchema;
      expect(
        inference.requiredFields(profile(provider: AsrProviderIds.inference)),
        isEmpty,
      );
      expect(
        inference.allowedFields(profile(provider: AsrProviderIds.inference)),
        {AsrSecretFields.apiKey},
      );
      expect(
        inference.isComplete(
          profile(provider: AsrProviderIds.inference),
          AsrSecretBundle.empty,
        ),
        isTrue,
      );
      expect(
        openAi.isComplete(profile(), const AsrSecretBundle(apiKey: 'sk-1')),
        isTrue,
      );
      expect(openAi.isComplete(profile(), AsrSecretBundle.empty), isFalse);
      expect(
        openAi.isComplete(
          profile(),
          const AsrSecretBundle(apiKey: 'has space'),
        ),
        isFalse,
      );
    });
  });

  group('OpenAI adapter wire shape', () {
    test(
      'default fields and Authorization match legacy wire byte shape',
      () async {
        final adapter = const AsrOpenAiAdapter();
        final wav = Uint8List.fromList(<int>[1, 2, 3, 4]);
        final request = adapter.buildBatch(
          profile(
            baseUrl: 'https://api.example.test/',
            model: 'model-a',
            language: 'zh',
          ),
          const AsrSecretBundle(apiKey: 'sk-test'),
          wav16k: wav,
        );
        expect(request.method, 'POST');
        expect(
          request.uri.toString(),
          'https://api.example.test/v1/audio/transcriptions',
        );
        expect(request.headers['Authorization'], 'Bearer sk-test');
        expect(
          request.contentType,
          startsWith('multipart/form-data; boundary='),
        );
        expect(request.contentLength, request.bodyBytes.length);
        final body = latin1.decode(request.bodyBytes);
        expect(body, contains('name="file"; filename="chunk.wav"'));
        expect(body, contains('name="response_format"\r\n\r\njson\r\n'));
        expect(body, contains('name="model"\r\n\r\nmodel-a\r\n'));
        expect(body, contains('name="language"\r\n\r\nzh\r\n'));
        final fmt = body.indexOf('name="response_format"');
        final model = body.indexOf('name="model"');
        final language = body.indexOf('name="language"');
        expect(fmt, lessThan(model));
        expect(model, lessThan(language));

        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final client = AsrHttpClient();
        addTearDown(client.close);
        final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;
        final adapted = adapter.buildBatch(
          profile(baseUrl: server.baseUrl, model: 'model-a', language: 'zh'),
          const AsrSecretBundle(apiKey: 'sk-test'),
          wav16k: wav,
        );
        final result = await client.send(adapted);
        expect(result.statusCode, 200);
        final upload = server.batches.single;
        expect(upload.uri.path, '/v1/audio/transcriptions');
        expect(upload.authorization, 'Bearer sk-test');
        expect(upload.parts.map((part) => part.name).toList(), [
          'file',
          'response_format',
          'model',
          'language',
        ]);
        expect(upload.wavBytes, wav);
        expect(upload.headers['content-length'], ['${adapted.contentLength}']);

        await client.send(
          AsrBatchRequest(
            method: 'POST',
            uri: endpoint.transcriptionsUri,
            headers: const <String, String>{},
            contentType: adapted.contentType,
            bodyBytes: adapted.bodyBytes,
          ),
        );
        expect(server.batches, hasLength(2));
        expect(
          server.batches.last.headers.containsKey('authorization'),
          isFalse,
        );
      },
    );

    test('empty model/language omitted; no key omits Authorization', () {
      final request = const AsrOpenAiAdapter().buildBatch(
        profile(baseUrl: 'https://api.example.test'),
        AsrSecretBundle.empty,
        wav16k: Uint8List(0),
      );
      final body = latin1.decode(request.bodyBytes);
      expect(body, contains('response_format'));
      expect(body, isNot(contains('name="model"')));
      expect(body, isNot(contains('name="language"')));
      expect(request.headers.containsKey('Authorization'), isFalse);
    });

    test('sanitizes multipart field newlines', () {
      final request = const AsrOpenAiAdapter().buildBatch(
        profile(
          baseUrl: 'https://api.example.test',
          model: 'model\r\nX-Injected: 1',
          language: 'zh\n',
        ),
        const AsrSecretBundle(apiKey: 'sk-test'),
        wav16k: Uint8List(0),
      );
      final body = latin1.decode(request.bodyBytes);
      expect(body, isNot(contains('\r\nX-Injected')));
      expect(body, contains('name="model"\r\n\r\nmodel  X-Injected: 1\r\n'));
      expect(body, contains('name="language"\r\n\r\nzh\r\n'));
    });

    test('field profiles map provider-specific fields', () {
      final minimal = const AsrOpenAiAdapter().buildBatch(
        profile(
          baseUrl: 'https://api.siliconflow.cn',
          model: 'FunAudioLLM/SenseVoiceSmall',
          language: 'zh',
          options: const {'fieldProfile': 'minimal'},
        ),
        const AsrSecretBundle(apiKey: 'sk-test'),
        wav16k: Uint8List(0),
      );
      final minimalBody = latin1.decode(minimal.bodyBytes);
      expect(minimalBody, contains('name="model"'));
      expect(minimalBody, isNot(contains('response_format')));
      expect(minimalBody, isNot(contains('name="language"')));

      final together = const AsrOpenAiAdapter().buildBatch(
        profile(
          baseUrl: 'https://api.together.ai',
          model: 'org/model',
          options: const {'fieldProfile': 'together'},
        ),
        const AsrSecretBundle(apiKey: 'sk-test'),
        wav16k: Uint8List(0),
      );
      expect(
        latin1.decode(together.bodyBytes),
        contains('name="language"\r\n\r\nauto\r\n'),
      );

      final mistral = const AsrOpenAiAdapter().buildBatch(
        profile(
          baseUrl: 'https://api.mistral.ai',
          model: 'model-x',
          language: 'fr',
          options: const {'fieldProfile': 'mistral'},
        ),
        const AsrSecretBundle(apiKey: 'sk-test'),
        wav16k: Uint8List(0),
      );
      final mistralBody = latin1.decode(mistral.bodyBytes);
      expect(mistralBody, isNot(contains('response_format')));
      expect(mistralBody, contains('name="language"\r\n\r\nfr\r\n'));

      final openaiPreset = findAsrProviderPreset('openai')!;
      expect(
        openaiPreset.options['languageField'],
        AsrOpenAiAdapter.languageFieldArray,
      );
      final gptTranscribe = const AsrOpenAiAdapter().buildBatch(
        profile(
          baseUrl: 'https://api.openai.com',
          model: 'gpt-transcribe',
          language: 'zh',
          options: openaiPreset.options,
        ),
        const AsrSecretBundle(apiKey: 'sk-test'),
        wav16k: Uint8List(0),
      );
      final gptBody = latin1.decode(gptTranscribe.bodyBytes);
      expect(gptBody, contains('name="languages[]"\r\n\r\nzh\r\n'));
      expect(gptBody, isNot(contains('name="language"')));
    });

    test('invalid base URL throws structured invalidRequest', () {
      expect(
        () => const AsrOpenAiAdapter().buildBatch(
          profile(baseUrl: 'file:///etc/passwd'),
          AsrSecretBundle.empty,
          wav16k: Uint8List(0),
        ),
        throwsA(
          isA<AsrProviderException>().having(
            (error) => error.error.kind,
            'kind',
            AsrProviderErrorKind.invalidRequest,
          ),
        ),
      );
    });

    test('parseBatchResponse extracts JSON text or plain text', () {
      const adapter = AsrOpenAiAdapter();
      expect(
        adapter.parseBatchResponse(200, const {}, '{"text":" hello "}'),
        'hello',
      );
      expect(adapter.parseBatchResponse(200, const {}, ' plain\n'), 'plain');
      expect(
        adapter.parseBatchResponse(200, const {}, '{"ok":true}'),
        '{"ok":true}',
      );
    });

    test('parseBatchResponse maps HTTP statuses without leaking body', () {
      const adapter = AsrOpenAiAdapter();
      const secretEcho =
          '{"error":{"code":"bad_key","message":"echo sk-secret"}}';
      for (final entry in <int, (AsrProviderErrorKind, bool)>{
        401: (AsrProviderErrorKind.auth, false),
        403: (AsrProviderErrorKind.auth, false),
        413: (AsrProviderErrorKind.invalidRequest, false),
        429: (AsrProviderErrorKind.quota, true),
        500: (AsrProviderErrorKind.server, true),
      }.entries) {
        AsrProviderException? caught;
        try {
          adapter.parseBatchResponse(entry.key, const {}, secretEcho);
        } on AsrProviderException catch (error) {
          caught = error;
        }
        expect(caught, isNotNull, reason: '${entry.key}');
        expect(caught!.error.kind, entry.value.$1, reason: '${entry.key}');
        expect(caught.error.httpStatus, entry.key);
        expect(caught.error.retryable, entry.value.$2, reason: '${entry.key}');
        expect(caught.error.providerCode, 'bad_key', reason: '${entry.key}');
        expect(caught.error.userMessageKey, isNot(contains('sk-secret')));
        expect(caught.error.toString(), isNot(contains('sk-secret')));
      }
    });
  });

  group('Inference adapter wire shape', () {
    test(
      'fields are file -> response_format -> optional language; no model',
      () async {
        final adapter = const AsrInferenceAdapter();
        final wav = Uint8List.fromList(<int>[9, 8, 7]);
        final request = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: 'http://127.0.0.1:8080',
            model: 'ignored-model',
            language: 'zh',
          ),
          const AsrSecretBundle(apiKey: 'sk-local'),
          wav16k: wav,
        );
        expect(request.uri.toString(), 'http://127.0.0.1:8080/inference');
        expect(request.headers['Authorization'], 'Bearer sk-local');
        final body = latin1.decode(request.bodyBytes);
        expect(body, contains('name="response_format"\r\n\r\njson\r\n'));
        expect(body, contains('name="language"\r\n\r\nzh\r\n'));
        expect(body, isNot(contains('name="model"')));
        expect(
          body.indexOf('name="file"'),
          lessThan(body.indexOf('name="response_format"')),
        );
        expect(
          body.indexOf('name="response_format"'),
          lessThan(body.indexOf('name="language"')),
        );

        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final client = AsrHttpClient();
        addTearDown(client.close);
        final adapted = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: server.baseUrl,
            model: 'ignored-model',
            language: 'zh',
          ),
          const AsrSecretBundle(apiKey: 'sk-local'),
          wav16k: wav,
        );
        final result = await client.send(adapted);
        expect(result.statusCode, 200);
        expect(result.headers.containsKey('content-type'), isTrue);
        final upload = server.batches.single;
        expect(upload.uri.path, '/inference');
        expect(upload.parts.map((part) => part.name).toList(), [
          'file',
          'response_format',
          'language',
        ]);
        expect(upload.authorization, 'Bearer sk-local');
        expect(
          adapter.parseBatchResponse(
            200,
            const {},
            jsonEncode(const {'text': 'ok'}),
          ),
          'ok',
        );
      },
    );

    test(
      'context is sent as a capped multipart field for context models only',
      () async {
        final adapter = const AsrInferenceAdapter();
        final wav = Uint8List.fromList(<int>[1, 2, 3]);
        final request = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: 'http://127.0.0.1:8080',
            language: 'zh',
            options: const <String, Object?>{
              AsrLocalEngineOptions.optionEngine:
                  AsrLocalEngineOptions.enginePcm2text,
              AsrLocalEngineOptions.optionContext: '  术语A\r\n术语B  ',
            },
          ),
          AsrSecretBundle.empty,
          wav16k: wav,
        );
        final body = utf8.decode(request.bodyBytes);
        expect(body, contains('name="context"\r\n\r\n术语A  术语B\r\n'));
        expect(body, isNot(contains('--context')));

        final cappedText = List.filled(683, '汉').join();
        final expectedCapped = List.filled(682, '汉').join();
        final capped = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: 'http://127.0.0.1:8080',
            options: <String, Object?>{
              AsrLocalEngineOptions.optionEngine:
                  AsrLocalEngineOptions.enginePcm2text,
              AsrLocalEngineOptions.optionContext: cappedText,
            },
          ),
          AsrSecretBundle.empty,
          wav16k: wav,
        );
        final cappedBody = utf8.decode(capped.bodyBytes);
        expect(
          cappedBody,
          contains('name="context"\r\n\r\n$expectedCapped\r\n'),
        );
        expect(cappedBody, isNot(contains(cappedText)));

        final cohere = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: 'http://127.0.0.1:8080',
            options: const <String, Object?>{
              AsrLocalEngineOptions.optionEngine:
                  AsrLocalEngineOptions.enginePcm2text,
              AsrLocalEngineOptions.optionModelId:
                  'whisper-large-v3-turbo-asr-8bit',
              AsrLocalEngineOptions.optionContext: 'ignored',
            },
          ),
          AsrSecretBundle.empty,
          wav16k: wav,
        );
        final cohereBody = utf8.decode(cohere.bodyBytes);
        expect(cohereBody, isNot(contains('name="context"')));

        final plain = adapter.buildBatch(
          profile(
            provider: AsrProviderIds.inference,
            baseUrl: 'http://127.0.0.1:8080',
            options: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'no engine option',
            },
          ),
          AsrSecretBundle.empty,
          wav16k: wav,
        );
        final plainBody = utf8.decode(plain.bodyBytes);
        expect(plainBody, isNot(contains('name="context"')));
      },
    );

    test('priority header maps live/draft/offline and defaults offline', () {
      final adapter = const AsrInferenceAdapter();
      final local = profile(
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:8080',
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
        },
      );
      for (final priority in AsrRequestPriority.values) {
        final request = adapter.buildBatch(
          local,
          AsrSecretBundle.empty,
          wav16k: Uint8List.fromList(<int>[1, 2]),
          priority: priority,
        );
        expect(
          request.headers[AsrPriorityHeader.name],
          AsrPriorityHeader.valueOf(priority),
        );
      }
      final defaulted = adapter.buildBatch(
        local,
        AsrSecretBundle.empty,
        wav16k: Uint8List.fromList(<int>[1, 2]),
      );
      expect(defaulted.headers[AsrPriorityHeader.name], 'offline');
      expect(AsrPriorityHeader.name, 'X-D3200-Priority');
    });

    test('empty language and no key omit fields/header', () {
      final request = const AsrInferenceAdapter().buildBatch(
        profile(provider: AsrProviderIds.inference),
        AsrSecretBundle.empty,
        wav16k: Uint8List(0),
      );
      expect(request.uri.toString(), 'http://127.0.0.1:8080/inference');
      final body = latin1.decode(request.bodyBytes);
      expect(body, isNot(contains('language')));
      expect(body, isNot(contains('model')));
      expect(request.headers.containsKey('Authorization'), isFalse);
    });

    test('openStream is unsupported for inference', () {
      expect(
        () => const AsrInferenceAdapter().openStream(
          profile(provider: AsrProviderIds.inference),
          AsrSecretBundle.empty,
          const AsrStreamOutput(),
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });
  });

  group('generic HTTP send', () {
    test('returns non-2xx with headers/body without throwing', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.transcriptionStatus = 429;
      server.transcriptionRetryAfter = '3';
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;
      final result = await client.send(
        AsrBatchRequest(
          method: 'POST',
          uri: endpoint.transcriptionsUri,
          headers: const <String, String>{'X-Test': '1'},
          contentType: 'application/octet-stream',
          bodyBytes: Uint8List.fromList(<int>[1, 2]),
        ),
      );
      expect(result.statusCode, 429);
      expect(result.text, contains('error'));
      expect(result.headers['retry-after'], '3');
      expect(server.batches.single.headers['x-test'], ['1']);
      expect(server.batches.single.headers['content-length'], ['2']);
    });
  });
}
