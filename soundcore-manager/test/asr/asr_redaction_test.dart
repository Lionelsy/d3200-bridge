import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/cloud_adapter_support.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('redactAsrSecretText', () {
    test('redacts all four bundle fields and leaves ordinary text intact', () {
      const bundle = AsrSecretBundle(
        apiKey: 'sk-bundle-api-key-123',
        appId: 'app-bundle-456',
        apiSecret: 'secret-bundle-789',
        accessToken: 'token-bundle-000',
      );
      final raw =
          'provider error for app=${bundle.appId}, key=${bundle.apiKey}, '
          'secret=${bundle.apiSecret}, access=${bundle.accessToken}; '
          'status=401 retry later';
      final redacted = redactAsrSecretText(raw, bundle: bundle);
      for (final value in bundle.values) {
        expect(redacted, isNot(contains(value)), reason: value);
      }
      expect(redacted, contains('status=401 retry later'));
      expect(redacted, contains('<redacted>'));
      expect(
        redactAsrSecretBundleText(raw, bundle),
        redacted,
      );
    });

    test('redacts URL-encoded and JSON-escaped occurrences', () {
      const raw = 'a+b/c=quote"slash\\end';
      final encoded = Uri.encodeQueryComponent(raw);
      final escaped = jsonEncode(raw).substring(1, jsonEncode(raw).length - 1);
      final text = 'url?x=$encoded json="$escaped"';
      final redacted = redactAsrSecretText(
        text,
        secrets: const <String>[raw],
      );
      expect(redacted, isNot(contains(encoded)));
      expect(redacted, isNot(contains(escaped)));
      expect(redacted, isNot(contains(raw)));
      expect(redacted, contains('url?x=<redacted>'));
    });

    test('masks provider headers and signed URL query parameters', () {
      const text =
          'X-Api-Access-Key: access-1\n'
          'X-Api-App-Key=app-1\n'
          'x-api-resource-id: res-1\n'
          'X-Api-Key: key-1\n'
          'xi-api-key: xi-1\n'
          'wss://iat-api.xfyun.cn/v2/iat?authorization=QUJD%2B%2F%3D'
          '&date=Wed%2C%2010%20Jul%202019%2007%3A35%3A43%20GMT'
          '&host=iat-api.xfyun.cn&signature=abc%2B&signa=def%3D&token=jwt-1';
      final redacted = redactAsrSecretText(text);
      for (final secret in <String>[
        'access-1',
        'app-1',
        'res-1',
        'key-1',
        'xi-1',
        'QUJD',
        'abc%2B',
        'def%3D',
        'jwt-1',
      ]) {
        expect(redacted, isNot(contains(secret)), reason: secret);
      }
      expect(redacted, contains('X-Api-Access-Key: <redacted>'));
      expect(redacted, contains('X-Api-App-Key: <redacted>'));
      expect(redacted, contains('x-api-resource-id: <redacted>'));
      expect(redacted, contains('X-Api-Key: <redacted>'));
      expect(redacted, contains('xi-api-key: <redacted>'));
      expect(redacted, contains('authorization=<redacted>'));
      expect(redacted, contains('signature=<redacted>'));
      expect(redacted, contains('signa=<redacted>'));
      expect(redacted, contains('token=<redacted>'));
      expect(redacted, contains('date=Wed%2C%2010%20Jul%202019'));
      expect(redacted, contains('host=iat-api.xfyun.cn'));
      expect(redacted, isNot(contains('iat-api.xfyun.cn?authorization=')));
      expect(redacted, isNot(contains('authorization=QUJD')));

      expect(
        redactAsrUrlQuery(
          'https://x.test/ws?authorization=a&signature=b&signa=c&token=d#frag',
        ),
        'https://x.test/ws?authorization=<redacted>&signature=<redacted>'
        '&signa=<redacted>&token=<redacted>#frag',
      );
      expect(
        redactAsrSignedUrl('https://x.test/ws?token=abc'),
        'https://x.test/ws?token=<redacted>',
      );
    });

    test('redaction is idempotent', () {
      const sample =
          'Authorization: Bearer sk-123456\n'
          'X-Api-Key: key-1\n'
          'https://h/p?authorization=abc&token=def';
      final once = redactAsrSecretText(sample);
      final twice = redactAsrSecretText(once);
      expect(twice, once);
    });
    test('short secrets are not globally replaced', () {
      const text = 'ordinary x and app=x text';
      expect(
        redactAsrSecretText(text, secrets: const <String>['x']),
        text,
      );
      expect(
        redactAsrSecretText('apiSecret=abc', secrets: const <String>['abc']),
        isNot(contains('=abc')),
      );
    });

    test('redacts Token/Basic schemes, assignments and encoded query keys', () {
      const text =
          'Authorization: Token tok-value-123\n'
          'Authorization: Basic dXNlcjpwYXNz\n'
          'apiSecret=secret-value accessToken=token-value\n'
          'GET /v2/iat?%61uthorization=encoded-secret&date=Wed\n';
      final redacted = redactAsrSecretText(text);
      for (final secret in <String>[
        'tok-value-123',
        'dXNlcjpwYXNz',
        'secret-value',
        'token-value',
        'encoded-secret',
      ]) {
        expect(redacted, isNot(contains(secret)), reason: secret);
      }
      expect(redacted, isNot(contains('Authorization: Token')));
      expect(redacted, isNot(contains('Authorization: Basic')));
      expect(redacted, contains('date=Wed'));
      expect(redacted, contains('%61uthorization=<redacted>'));
    });
  });

  group('diagnostics export redaction', () {
    test('masks new provider headers and sensitive query parameters', () {
      const sample =
          'X-Api-Access-Key: access-secret\n'
          'X-Api-App-Key: app-secret\n'
          'x-api-resource-id: resource-secret\n'
          'X-Api-Key: key-secret\n'
          'xi-api-key: xi-secret\n'
          'url wss://iat-api.xfyun.cn/v2/iat?authorization=auth-secret'
          '&date=Wed&host=iat-api.xfyun.cn&signature=sig-secret'
          '&signa=signa-secret&token=token-secret\n'
          'ordinary line stays';
      final result = redactDiagnosticsText(
        sample,
        homeDirectory: '/Users/tester',
      );
      for (final secret in <String>[
        'access-secret',
        'app-secret',
        'resource-secret',
        'key-secret',
        'xi-secret',
        'auth-secret',
        'sig-secret',
        'signa-secret',
        'token-secret',
      ]) {
        expect(result.text, isNot(contains(secret)), reason: secret);
      }
      expect(result.text, contains('date=Wed'));
      expect(result.text, contains('host=iat-api.xfyun.cn'));
      expect(result.text, contains('ordinary line stays'));
      expect(result.text, contains('<redacted>'));
      final again = redactDiagnosticsText(
        result.text,
        homeDirectory: '/Users/tester',
      );
      expect(again.text, result.text);
    });

    test('masks Token/Basic Authorization, secret assignments and encoded query keys', () {
      const sample =
          'Authorization: Token tok-value-123\n'
          'Authorization: Basic dXNlcjpwYXNz\n'
          'apiSecret=secret-value accessToken=token-value\n'
          'GET /v2/iat?%61uthorization=encoded-secret&date=Wed&host=iat-api.xfyun.cn\n';
      final result = redactDiagnosticsText(
        sample,
        homeDirectory: '/Users/tester',
      );
      for (final secret in <String>[
        'tok-value-123',
        'dXNlcjpwYXNz',
        'secret-value',
        'token-value',
        'encoded-secret',
      ]) {
        expect(result.text, isNot(contains(secret)), reason: secret);
      }
      expect(result.text, contains('Authorization: <redacted>'));
      expect(result.text, contains('%61uthorization=<redacted>'));
      expect(result.text, contains('date=Wed'));
      expect(result.text, contains('host=iat-api.xfyun.cn'));
    });

    test('existing Authorization/Bearer/prefix redaction still works', () {
      const sample =
          'Authorization: Bearer sk-abcdef123456\n'
          'api_key=abc123\n';
      final result = redactDiagnosticsText(
        sample,
        homeDirectory: '/Users/tester',
      );
      expect(result.text, isNot(contains('sk-abcdef123456')));
      expect(result.text, isNot(contains('abc123')));
      expect(result.text, contains('Authorization: Bearer <redacted>'));
    });

    test('redactAsrSecretText redacts URL userinfo and broadened query parameters idempotently', () {
      const sample =
          'connect https://user:secretpw@api.example.com/ws'
          '?appid=ifly123&access_token=tok456&api_secret=sec789&auth=au000'
          '&key=k111&x-amz-signature=amz1&x-amz-credential=amz2'
          '&x-amz-security-token=amz3&ossaccesskeyid=oss4&host=api.example.com';
      final once = redactAsrSecretText(sample);
      for (final secret in const <String>[
        'user:secretpw',
        'ifly123',
        'tok456',
        'sec789',
        'au000',
        'k111',
        'amz1',
        'amz2',
        'amz3',
        'oss4',
      ]) {
        expect(once, isNot(contains(secret)), reason: secret);
      }
      expect(once, contains('https://<redacted>@api.example.com/ws'));
      expect(once, contains('host=api.example.com'));
      expect(redactAsrSecretText(once), once);
    });

    test('cloud adapter URL resolvers reject embedded userinfo credentials', () {
      final withUserInfo = AsrProfile(
        id: 'p_userinfo',
        label: 'Test',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://user:pass@asr.example.com/v1',
      );
      expect(
        resolveCloudWsEndpoint(
          withUserInfo,
          defaultBaseUrl: 'wss://asr.example.com',
          defaultPath: '/v1/stream',
        ),
        isNull,
      );
      expect(
        resolveRequiredWsEndpoint(withUserInfo, defaultPath: '/v1/stream'),
        isNull,
      );
      expect(
        resolveRequiredHttpEndpoint(
          withUserInfo,
          defaultBaseUrl: 'https://asr.example.com',
          defaultPath: '/v1/audio',
        ),
        isNull,
      );
    });

    test('AsrWebSocketConnection.connect sanitizes HttpException message on malformed response', () async {
      HttpOverrides.global = null;
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) async {
        // Send an invalid HTTP status line containing a secret-like token so
        // dart:io throws HttpException whose message would otherwise leak raw text.
        socket.write('NOT-HTTP Bearer sk-raw-ws-leak-99999\r\n\r\n');
        await socket.flush();
        await socket.close();
      });

      AsrTransportException? caught;
      try {
        final conn = await AsrWebSocketConnection.connect(
          Uri.parse('ws://127.0.0.1:${server.port}/v1/stream?token=query-secret-888'),
          bearer: 'sk-raw-ws-leak-99999',
          timeout: const Duration(seconds: 3),
          redactQuery: true,
        );
        await conn.close();
      } on AsrTransportException catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(caught!.message, isNot(contains('sk-raw-ws-leak-99999')));
      expect(caught.message, isNot(contains('query-secret-888')));
      expect(caught.wsFailureDetail ?? '', isNot(contains('sk-raw-ws-leak-99999')));
      expect(caught.wsFailureDetail ?? '', isNot(contains('query-secret-888')));
    });
  });
}
