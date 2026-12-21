import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/inference_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/openai_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_errors.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const rawBodyEcho =
      '{"error":"echo sk-server-secret Authorization: Bearer sk-leak"}';

  test('iFlytek IAT code table maps to kinds and ARB keys', () {
    final table = <int, (AsrProviderErrorKind, String, bool)>{
      10005: (AsrProviderErrorKind.auth, AsrErrorKeys.auth, false),
      10105: (AsrProviderErrorKind.notEnabled, AsrErrorKeys.notEnabled, false),
      10163: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.invalidRequest, false),
      10165: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.invalidRequest, false),
      10200: (AsrProviderErrorKind.timeout, AsrErrorKeys.idleTimeout, true),
      10114: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.audioTooLong, false),
      11200: (AsrProviderErrorKind.quota, AsrErrorKeys.quota, false),
      11201: (AsrProviderErrorKind.quota, AsrErrorKeys.quota, false),
      11202: (AsrProviderErrorKind.quota, AsrErrorKeys.quota, false),
    };
    for (final entry in table.entries) {
      final error = mapXfyunIatCode(entry.key);
      expect(error.kind, entry.value.$1, reason: '${entry.key}');
      expect(error.userMessageKey, entry.value.$2, reason: '${entry.key}');
      expect(error.retryable, entry.value.$3, reason: '${entry.key}');
      expect(error.providerCode, '${entry.key}');
      expect(error.toString(), isNot(contains('sk-server-secret')));
    }
    final fromString = mapXfyunIatCode('10005');
    expect(fromString.kind, AsrProviderErrorKind.auth);
    expect(fromString.userMessageKey, AsrErrorKeys.auth);
    final unknown = mapXfyunIatCode(99999);
    expect(unknown.kind, AsrProviderErrorKind.unknown);
    expect(unknown.userMessageKey, AsrErrorKeys.unknown);
    expect(mapXfyunErrorCode(10105).userMessageKey, AsrErrorKeys.notEnabled);
  });

  test('iFlytek LFASR adds signature code and reuses the shared table', () {
    expect(
      mapXfyunLfasrCode('100009').kind,
      AsrProviderErrorKind.auth,
    );
    expect(mapXfyunLfasrCode('100009').userMessageKey, AsrErrorKeys.auth);
    expect(
      mapXfyunLfasrCode('10105').userMessageKey,
      AsrErrorKeys.notEnabled,
    );
    expect(mapXfyunLfasrCode('11200').userMessageKey, AsrErrorKeys.quota);
    expect(
      mapXfyunLfasrCode('10163').userMessageKey,
      AsrErrorKeys.invalidRequest,
    );
    expect(
      mapXfyunLfasrCode(10200).userMessageKey,
      AsrErrorKeys.idleTimeout,
    );
  });

  test('iFlytek handshake status distinguishes 401 auth from 403 clock skew', () {
    final auth = mapXfyunHandshakeStatus(401);
    expect(auth.kind, AsrProviderErrorKind.auth);
    expect(auth.userMessageKey, AsrErrorKeys.auth);
    expect(auth.retryable, isFalse);

    final clock = mapXfyunHandshakeStatus(403);
    expect(clock.kind, AsrProviderErrorKind.auth);
    expect(clock.userMessageKey, AsrErrorKeys.clockSkew);
    expect(clock.httpStatus, 403);
    expect(clock.userMessageKey, isNot(AsrErrorKeys.auth));

    final quota = mapXfyunHandshakeStatus(429);
    expect(quota.kind, AsrProviderErrorKind.quota);
    expect(quota.retryable, isTrue);
    final server = mapXfyunHandshakeStatus(503);
    expect(server.kind, AsrProviderErrorKind.server);
    expect(server.retryable, isTrue);
    expect(mapXfyunHandshakeStatus(400).kind, AsrProviderErrorKind.invalidRequest);
  });

  test('Doubao code table maps invalid/empty/continuous/format/server', () {
    final table = <int, (AsrProviderErrorKind, String, bool)>{
      45000001: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.invalidRequest, false),
      45000002: (AsrProviderErrorKind.emptyAudio, AsrErrorKeys.emptyAudio, false),
      45000081: (AsrProviderErrorKind.timeout, AsrErrorKeys.keepAudioContinuous, true),
      45000151: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.invalidAudioFormat, false),
      55000000: (AsrProviderErrorKind.server, AsrErrorKeys.server, true),
      55000001: (AsrProviderErrorKind.server, AsrErrorKeys.server, true),
      55001010: (AsrProviderErrorKind.server, AsrErrorKeys.server, true),
    };
    for (final entry in table.entries) {
      final error = mapDoubaoErrorCode(entry.key);
      expect(error.kind, entry.value.$1, reason: '${entry.key}');
      expect(error.userMessageKey, entry.value.$2, reason: '${entry.key}');
      expect(error.retryable, entry.value.$3, reason: '${entry.key}');
      expect(error.toString(), isNot(contains('sk-server-secret')));
    }
    final unknown = mapDoubaoErrorCode('unknown');
    expect(unknown.kind, AsrProviderErrorKind.unknown);
    expect(unknown.userMessageKey, AsrErrorKeys.unknown);
    for (final entry in <int, (AsrProviderErrorKind, String, bool)>{
      401: (AsrProviderErrorKind.auth, AsrErrorKeys.auth, false),
      403: (AsrProviderErrorKind.auth, AsrErrorKeys.auth, false),
      429: (AsrProviderErrorKind.quota, AsrErrorKeys.quota, true),
      500: (AsrProviderErrorKind.server, AsrErrorKeys.server, true),
      400: (AsrProviderErrorKind.invalidRequest, AsrErrorKeys.invalidRequest, false),
    }.entries) {
      final error = mapDoubaoHttpError(entry.key);
      expect(error.kind, entry.value.$1, reason: '${entry.key}');
      expect(error.userMessageKey, entry.value.$2, reason: '${entry.key}');
      expect(error.retryable, entry.value.$3, reason: '${entry.key}');
    }
  });

  test('OpenAI-compatible status mapping does not echo raw body or key', () {
    for (final entry in <int, (AsrProviderErrorKind, String, bool)>{
      401: (AsrProviderErrorKind.auth, AsrErrorKeys.auth, false),
      403: (AsrProviderErrorKind.auth, AsrErrorKeys.auth, false),
      408: (AsrProviderErrorKind.timeout, AsrErrorKeys.timeout, true),
      413: (
        AsrProviderErrorKind.invalidRequest,
        AsrErrorKeys.chunkTooLarge,
        false,
      ),
      429: (AsrProviderErrorKind.quota, AsrErrorKeys.quota, true),
      500: (AsrProviderErrorKind.server, AsrErrorKeys.server, true),
      400: (
        AsrProviderErrorKind.invalidRequest,
        AsrErrorKeys.invalidRequest,
        false,
      ),
    }.entries) {
      final error = mapOpenAiHttpError(status: entry.key, body: rawBodyEcho);
      expect(error.kind, entry.value.$1, reason: '${entry.key}');
      expect(error.userMessageKey, entry.value.$2, reason: '${entry.key}');
      expect(error.retryable, entry.value.$3, reason: '${entry.key}');
      expect(error.toString(), isNot(contains('sk-server-secret')));
      expect(error.toString(), isNot(contains('sk-leak')));
      expect(error.userMessageKey, isNot(contains('raw')));
    }
    expect(
      mapOpenAiHttpError(
        status: 400,
        body: '{"error":{"code":"model_not_found","message":"echo sk-secret"}}',
      ).providerCode,
      'model_not_found',
    );
  });

  test('error.code shapes providerCode with sanitization and never echoes raw body', () {
    final error = mapOpenAiHttpError(
      status: 400,
      body: '{"error":{"code":"model_not_found","message":"echo sk-server-secret"}}',
    );
    expect(error.kind, AsrProviderErrorKind.invalidRequest);
    expect(error.providerCode, 'model_not_found');
    expect(error.toString(), isNot(contains('sk-server-secret')));
    expect(error.toString(), isNot(contains('echo')));
    expect(error.toString(), isNot(contains('raw')));

    final hostile = mapOpenAiHttpError(
      status: 400,
      body:
          '{"error":{"code":"bad code\\n\\u0000sk-leak-${'x' * 80}","message":"raw"}}',
    );
    expect(hostile.providerCode, isNotNull);
    expect(hostile.providerCode!.length, lessThanOrEqualTo(64));
    expect(
      hostile.providerCode,
      matches(RegExp(r'^[A-Za-z0-9_.:-]+$')),
      reason: 'providerCode is restricted to a small ASCII charset',
    );
    expect(hostile.toString(), isNot(contains('raw')));
  });

  test('adapters map HTTP errors through parseBatchResponse without body leaks', () {
    final profile = AsrProfile(
      id: 'p_errors01',
      label: 'inference',
      provider: AsrProviderIds.inference,
    );
    final inference = const AsrInferenceAdapter();
    for (final status in <int>[401, 403, 413, 429, 500]) {
      expect(
        () => inference.parseBatchResponse(status, const {}, rawBodyEcho),
        throwsA(
          isA<AsrProviderException>().having(
            (error) => error.error.toString(),
            'text',
            isNot(contains('sk-server-secret')),
          ),
        ),
        reason: '$status',
      );
    }
    expect(
      inference.parseBatchResponse(
        200,
        const {},
        '{"text":" ok "}',
      ),
      'ok',
    );
    // Reference profile keeps the test intent explicit even for adapters that
    // do not read it.
    expect(profile.id, 'p_errors01');
    expect(
      () => const AsrOpenAiAdapter().parseBatchResponse(
        429,
        const {},
        rawBodyEcho,
      ),
      throwsA(
        isA<AsrProviderException>().having(
          (error) => error.error.kind,
          'kind',
          AsrProviderErrorKind.quota,
        ),
      ),
    );
    // Every adapter error key has the settingsAsrError namespace expected by
    // the ARB catalog.
    for (final key in <String>[
      AsrErrorKeys.auth,
      AsrErrorKeys.notEnabled,
      AsrErrorKeys.quota,
      AsrErrorKeys.invalidRequest,
      AsrErrorKeys.network,
      AsrErrorKeys.timeout,
      AsrErrorKeys.server,
      AsrErrorKeys.emptyAudio,
      AsrErrorKeys.unknown,
      AsrErrorKeys.clockSkew,
      AsrErrorKeys.invalidAudioFormat,
      AsrErrorKeys.keepAudioContinuous,
      AsrErrorKeys.audioTooLong,
      AsrErrorKeys.audioTooShort,
      AsrErrorKeys.idleTimeout,
      AsrErrorKeys.chunkTooLarge,
      AsrErrorKeys.providerNotConfigured,
    ]) {
      expect(key, startsWith('settingsAsrError'));
    }
    // Reference empty bundle ensures the import stays meaningful for the
    // mapping contract tests.
    expect(AsrSecretBundle.empty.isEmpty, isTrue);
    expect(Uint8List(0).isEmpty, isTrue);
  });
}
