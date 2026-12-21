import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_iat_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_lfasr_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_cloud_fakes.dart';

Uint8List _pcmFrame({int amplitude = 1000}) {
  final bytes = Uint8List(AsrXfyunIatAdapter.frameBytes);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < bytes.length ~/ 2; i++) {
    view.setInt16(i * 2, amplitude == 0 ? 0 : (i.isEven ? amplitude : -amplitude), Endian.little);
  }
  return bytes;
}

Uint8List _wav16k(int seconds, {int amplitude = 0}) {
  final dataLength = 16000 * 2 * seconds;
  final bytes = Uint8List(44 + dataLength);
  final view = ByteData.sublistView(bytes);
  void writeAscii(int offset, String value) {
    bytes.setRange(offset, offset + value.length, value.codeUnits);
  }

  writeAscii(0, 'RIFF');
  view.setUint32(4, 36 + dataLength, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 1, Endian.little);
  view.setUint32(24, 16000, Endian.little);
  view.setUint32(28, 32000, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  writeAscii(36, 'data');
  view.setUint32(40, dataLength, Endian.little);
  if (amplitude != 0) {
    for (var i = 0; i < dataLength ~/ 2; i++) {
      view.setInt16(44 + i * 2, (i.isEven ? amplitude : -amplitude), Endian.little);
    }
  }
  return bytes;
}

AsrProfile _iatProfile({
  String baseUrl = '',
  String language = 'zh',
  Map<String, Object?> options = const <String, Object?>{},
  int timeoutMs = 1000,
}) => AsrProfile(
  id: 'p_iat00001',
  label: 'iFlytek Dictation',
  provider: AsrProviderIds.xfyunIat,
  baseUrl: baseUrl,
  language: language,
  timeoutMs: timeoutMs,
  options: options,
);

AsrProfile _lfasrProfile({
  String baseUrl = '',
  Map<String, Object?> options = const <String, Object?>{},
  int timeoutMs = 2000,
}) => AsrProfile(
  id: 'p_lfasr001',
  label: 'iFlytek Files',
  provider: AsrProviderIds.xfyunLfasr,
  baseUrl: baseUrl,
  timeoutMs: timeoutMs,
  options: options,
);

const _secret = AsrSecretBundle(
  appId: 'app-test',
  apiKey: 'key-test',
  apiSecret: 'secret-test',
);

/// Fake LFASR HTTP server: records requests and returns queued responses.
class _FakeLfasrHttp {
  _FakeLfasrHttp._(this._server);

  static Future<_FakeLfasrHttp> start({
    required String uploadJson,
    required List<String> resultJsonSequence,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeLfasrHttp._(server);
    var resultIndex = 0;
    server.listen((request) async {
      final body = await request.fold<List<int>>(<int>[], (acc, chunk) {
        acc.addAll(chunk);
        return acc;
      });
      fake.requests.add(
        _LfasrHttpRequest(
          method: request.method,
          uri: request.uri,
          contentType: request.headers.contentType?.mimeType,
          bodyBytes: Uint8List.fromList(body),
        ),
      );
      request.response.persistentConnection = false;
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/v2/api/upload') {
        request.response.write(uploadJson);
      } else if (request.uri.path == '/v2/api/getResult') {
        final index = resultIndex < resultJsonSequence.length
            ? resultIndex
            : resultJsonSequence.length - 1;
        resultIndex++;
        request.response.write(resultJsonSequence[index]);
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
    return fake;
  }

  final HttpServer _server;
  final List<_LfasrHttpRequest> requests = <_LfasrHttpRequest>[];
  int get port => _server.port;

  Future<void> close() => _server.close(force: true);
}

class _LfasrHttpRequest {
  _LfasrHttpRequest({
    required this.method,
    required this.uri,
    required this.contentType,
    required this.bodyBytes,
  });

  final String method;
  final Uri uri;
  final String? contentType;
  final Uint8List bodyBytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('iFlytek signing golden vectors', () {
    test('RFC1123 date and IAT signature authorization golden', () {
      final date = xfyunRfc1123Date(DateTime.utc(2019, 7, 10, 7, 35, 43));
      expect(date, 'Wed, 10 Jul 2019 07:35:43 GMT');
      const host = 'iat-api.xfyun.cn';
      const path = '/v2/iat';
      const apiKey = 'keyxxxxxxxx8ee279348519exxxxxxxx';
      const apiSecret = 'secretxxxxxxxx2df7900c09xxxxxxxx';
      final signature = xfyunIatSignature(
        host: host,
        path: path,
        date: date,
        apiSecret: apiSecret,
      );
      expect(signature, 'Hp3Ty4ZkSBmL8jKyOLpQiv9Sr5nvmeYEH7WsL/ZO2Jg=');
      final authorization = xfyunIatAuthorization(
        host: host,
        path: path,
        date: date,
        apiKey: apiKey,
        apiSecret: apiSecret,
      );
      expect(
        authorization,
        'YXBpX2tleT0ia2V5eHh4eHh4eHg4ZWUyNzkzNDg1MTlleHh4eHh4eHgiLCBhbGdvcml0aG09ImhtYWMtc2hhMjU2IiwgaGVhZGVycz0iaG9zdCBkYXRlIHJlcXVlc3QtbGluZSIsIHNpZ25hdHVyZT0iSHAzVHk0WmtTQm1MOGpLeU9McFFpdjlTcjVudm1lWUVIN1dzTC9aTzJKZz0i',
      );
      final decoded = utf8.decode(base64.decode(authorization));
      expect(decoded, contains('api_key="$apiKey"'));
      expect(decoded, contains('algorithm="hmac-sha256"'));
      expect(decoded, contains('headers="host date request-line"'));
      expect(decoded, contains('signature="$signature"'));
    });

    test('signed URL encodes query values and re-signs per call', () {
      final base = Uri.parse('wss://iat-api.xfyun.cn/v2/iat');
      final first = xfyunIatSignedUri(
        baseUri: base,
        apiKey: 'key-1',
        apiSecret: 'secret-1',
        now: DateTime.utc(2019, 7, 10, 7, 35, 43),
      );
      expect(first.scheme, 'wss');
      expect(first.host, 'iat-api.xfyun.cn');
      expect(first.path, '/v2/iat');
      expect(first.queryParameters['host'], 'iat-api.xfyun.cn');
      expect(first.queryParameters['date'], 'Wed, 10 Jul 2019 07:35:43 GMT');
      final rawQuery = first.query;
      expect(rawQuery, contains('date=Wed%2C%2010%20Jul%202019%2007%3A35%3A43%20GMT'));
      expect(rawQuery, contains('authorization='));
      final decodedAuth = utf8.decode(
        base64.decode(first.queryParameters['authorization']!),
      );
      expect(
        Uri.encodeComponent(first.queryParameters['authorization']!),
        isNotEmpty,
      );
      expect(decodedAuth, contains('signature="'));

      final second = xfyunIatSignedUri(
        baseUri: base,
        apiKey: 'key-1',
        apiSecret: 'secret-1',
        now: DateTime.utc(2019, 7, 10, 7, 36, 43),
      );
      expect(
        second.queryParameters['authorization'],
        isNot(first.queryParameters['authorization']),
        reason: 'each handshake signs a fresh URL',
      );
      expect(second.queryParameters['date'], isNot(first.queryParameters['date']));
    });

    test('LFASR signa matches the official sample vector', () {
      expect(xfyunMd5Hex('595f23df1512041814'), '0829d4012497c14a30e7e72aeebe565e');
      expect(
        xfyunLfasrSigna(
          appId: '595f23df',
          apiSecret: 'd9f4aa7ea6d94faca62cd88a28fd5234',
          timestampSeconds: 1512041814,
        ),
        'IrrzsJeOFk1NGfJHW6SkHUoN9CU=',
      );
    });
  });

  group('IAT frame structure', () {
    test('first/mid/last frames and 1280-byte slicing', () {
      final audio = Uint8List.fromList(List<int>.generate(3000, (i) => i % 256));
      final frames = splitXfyunIatFrames(audio);
      expect(frames.map((frame) => frame.length).toList(), [1280, 1280, 440]);

      final first = xfyunIatFirstFrame(
        appId: 'app-1',
        audio: frames.first,
        language: 'zh_cn',
        accent: 'mandarin',
        dwa: 'wpgs',
        eos: 2000,
      );
      expect((first['common'] as Map)['app_id'], 'app-1');
      final business = first['business'] as Map;
      expect(business['language'], 'zh_cn');
      expect(business['domain'], 'iat');
      expect(business['accent'], 'mandarin');
      expect(business['dwa'], 'wpgs');
      expect(business['eos'], 2000);
      final firstData = first['data'] as Map;
      expect(firstData['status'], 0);
      expect(firstData['format'], 'audio/L16;rate=16000');
      expect(firstData['encoding'], 'raw');
      expect(base64.decode(firstData['audio'] as String).length, 1280);

      final mid = xfyunIatAudioFrame(frames[1]);
      final midData = mid['data'] as Map;
      expect(midData['status'], 1);
      expect((midData['audio'] as String).length, lessThanOrEqualTo(13000));
      expect(base64.decode(midData['audio'] as String).length, 1280);

      final last = xfyunIatLastFrame();
      expect(jsonEncode(last), '{"data":{"status":2}}');
    });

    test('wpgs official pgs/rg sequence uses closed sn ranges, max-sc cw and seg_id/ls', () {
      // Official shape from iFlytek IAT WebAPI documentation (/v2/iat,
      // business.dwa=wpgs, dynamic correction): results carry sn, pgs
      // (apd|rpl), rg=[start,end] (closed sn range replaced by an rpl result),
      // ls=true on the last result of a segment, optional seg_id, and ws[].cw[]
      // candidates with confidence sc. A replacement result's own sn sits
      // outside the range it replaces, so deleting the closed range must not
      // discard earlier slices.
      final merger = XfyunIatResultMerger();
      Map<String, Object?> result({
        required int sn,
        String? pgs,
        List<int>? rg,
        bool? ls,
        Object? segId,
        List<Map<String, Object?>>? ws,
      }) => <String, Object?>{
        'sn': sn,
        'pgs': ?pgs,
        'rg': ?rg,
        'ls': ?ls,
        'seg_id': ?segId,
        'ws': ws ??
            <Object?>[
              <String, Object?>{
                'cw': <Object?>[
                  <String, Object?>{'w': '', 'sc': 1},
                ],
              },
            ],
      };
      String apply(Map<String, Object?> item) => merger.apply(item);
      List<Map<String, Object?>> word(String text, {bool withSc = true}) =>
          <Map<String, Object?>>[
            <String, Object?>{
              'w': text,
              if (withSc) 'sc': 1,
            },
          ];

      expect(apply(result(sn: 1, pgs: 'apd', segId: 's1', ws: word('今天'))), '今天');
      expect(apply(result(sn: 2, pgs: 'apd', segId: 's1', ws: word('天气'))), '今天天气');
      expect(
        apply(result(sn: 3, pgs: 'rpl', rg: <int>[1, 2], segId: 's1', ws: word('今天天气真'))),
        '今天天气真',
        reason: 'closed sn range [1,2] removes both slices; open interval would keep 天气',
      );
      // cw candidates pick the highest sc (not concatenation), falling back to
      // the first candidate when sc is absent.
      expect(
        apply(result(
          sn: 4,
          pgs: 'apd',
          segId: 's1',
          ws: <Map<String, Object?>>[
            <String, Object?>{
              'cw': <Object?>[
                <String, Object?>{'w': '错', 'sc': 0.2},
                <String, Object?>{'w': '不错', 'sc': 0.9},
                <String, Object?>{'w': '还行', 'sc': 0.5},
              ],
            },
          ],
        )),
        '今天天气真不错',
      );
      expect(
        apply(result(
          sn: 5,
          pgs: 'apd',
          segId: 's1',
          ws: <Map<String, Object?>>[
            <String, Object?>{
              'cw': <Object?>[
                <String, Object?>{'w': '。'},
                <String, Object?>{'w': '？'},
              ],
            },
          ],
        )),
        '今天天气真不错。',
        reason: 'first candidate wins when no cw candidate has sc',
      );
      // A new seg_id commits the previous segment before appending; ls=true
      // commits the active segment as final.
      expect(
        apply(result(sn: 1, pgs: 'apd', segId: 's2', ws: word('第二段'))),
        '今天天气真不错。第二段',
      );
      expect(
        apply(result(sn: 2, pgs: 'apd', ls: true, segId: 's2', ws: word('结束'))),
        '今天天气真不错。第二段结束',
      );
      expect(apply(result(sn: 1, pgs: 'apd', segId: 's2', ws: word('新段'))), '今天天气真不错。第二段结束新段');
      merger.clear();
      expect(merger.text, '');
      expect(merger.isEmpty, isTrue);
    });

    test('invalid sn or rg results are skipped fail-closed', () {
      final merger = XfyunIatResultMerger();
      Map<String, Object?> result({
        Object? sn,
        String? pgs,
        Object? rg,
        List<Map<String, Object?>>? ws,
      }) => <String, Object?>{
        'sn': ?sn,
        'pgs': ?pgs,
        'rg': ?rg,
        'ws': ws ??
            <Object?>[
              <String, Object?>{
                'cw': <Object?>[
                  <String, Object?>{'w': '甲', 'sc': 1},
                ],
              },
            ],
      };
      expect(merger.apply(result(sn: 1, pgs: 'apd')), '甲');
      expect(
        merger.apply(result(sn: 2, pgs: 'rpl', rg: <Object?>['bad', 2])),
        '甲',
        reason: 'malformed rg skips the whole replacement result',
      );
      expect(
        merger.apply(result(sn: 2, pgs: 'rpl', rg: <Object?>[0, 1])),
        '甲',
        reason: 'non-positive rg bounds are invalid',
      );
      expect(
        merger.apply(result(sn: 'x', pgs: 'apd')),
        '甲',
        reason: 'malformed sn is skipped',
      );
      expect(
        merger.apply(result(sn: -1, pgs: 'apd')),
        '甲',
        reason: 'non-positive sn is skipped',
      );
      expect(
        merger.apply(result(sn: 2, pgs: 'apd')),
        '甲甲',
        reason: 'valid next result still applies after skipped frames',
      );
    });
  });

  group('IAT rotation state machine', () {
    test('pre-open at 45 s, silence switch after 50 s, hard cut at 58 s', () {
      final t0 = DateTime.utc(2026, 1, 1);
      final tracker = XfyunIatRotationTracker(
        policy: const XfyunIatRotationPolicy(),
        startedAt: t0,
      );
      expect(
        tracker.step(
          now: t0.add(const Duration(seconds: 44)),
          isSilentFrame: false,
        ),
        XfyunIatRotationAction.none,
      );
      expect(
        tracker.step(
          now: t0.add(const Duration(seconds: 45)),
          isSilentFrame: false,
        ),
        XfyunIatRotationAction.preOpen,
      );
      expect(tracker.preOpenRequested, isTrue);
      expect(
        tracker.step(
          now: t0.add(const Duration(seconds: 46)),
          isSilentFrame: false,
        ),
        XfyunIatRotationAction.none,
        reason: 'preOpen is requested only once',
      );
      for (var i = 0; i < 7; i++) {
        expect(
          tracker.step(
            now: t0.add(const Duration(seconds: 50)),
            isSilentFrame: true,
          ),
          XfyunIatRotationAction.none,
          reason: '7 * 40 ms = 280 ms < 300 ms',
        );
      }
      final switched = tracker.step(
        now: t0.add(const Duration(seconds: 50)),
        isSilentFrame: true,
      );
      expect(switched, XfyunIatRotationAction.switchSegment);
      expect(tracker.consecutiveSilenceMs, 320);

      tracker.reset(t0.add(const Duration(seconds: 50)));
      expect(
        tracker.step(
          now: t0.add(const Duration(seconds: 108)),
          isSilentFrame: false,
        ),
        XfyunIatRotationAction.hardCut,
        reason: 'hard cut at T+58 s even without silence',
      );
    });
  });

  group('IAT adapter wire shape and errors', () {
    test('plan=none, schema and session frames/events', () async {
      const adapter = AsrXfyunIatAdapter();
      expect(adapter.id, AsrProviderIds.xfyunIat);
      expect(adapter.plan(_iatProfile()), AsrPreparationPlan.none);
      expect(
        adapter.secretSchema.requiredFields(_iatProfile()),
        {
          AsrSecretFields.appId,
          AsrSecretFields.apiKey,
          AsrSecretFields.apiSecret,
        },
      );
      expect(adapter.capabilities.supportsStream, isTrue);
      expect(adapter.capabilities.fileViaStream, isTrue);

      final received = <String>[];
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          received.add(data);
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'sid': 's1',
              'data': <String, Object?>{
                'status': 1,
                'result': <String, Object?>{
                  'sn': 1,
                  'pgs': 'apd',
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': '今天'},
                      ],
                    },
                  ],
                },
              },
            });
            await connection.sendText(<String, Object?>{
              'code': 0,
              'sid': 's1',
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 2,
                  'pgs': 'apd',
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': '你好'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);

      final ready = Completer<void>();
      final partials = <String>[];
      final finals = <String>[];
      final errors = <AsrProviderError>[];
      final session = adapter.openStream(
        _iatProfile(
          baseUrl: '${wsServer.wsBase}/v2/iat',
          language: 'zh',
        ),
        _secret,
        AsrStreamOutput(
          onReady: () {
            if (!ready.isCompleted) ready.complete();
          },
          onPartial: partials.add,
          onFinal: finals.add,
          onError: errors.add,
        ),
      );
      addTearDown(() async {
        try {
          await session.close();
        } catch (_) {}
      });
      await wsServer.waitForConnections(1);
      await ready.future.timeout(const Duration(seconds: 5));

      final connection = wsServer.connections.single;
      expect(connection.uri.path, '/v2/iat');
      expect(connection.uri.queryParameters['host'], '127.0.0.1:${wsServer.port}');
      expect(connection.uri.queryParameters['date'], isNotEmpty);
      expect(connection.uri.queryParameters['authorization'], isNotEmpty);
      expect(connection.headers['authorization'], isNull);

      final audio = Uint8List.fromList(
        List<int>.generate(1280 * 2 + 100, (i) => (i % 256)),
      );
      session.sendPcm16(audio);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await session.close().timeout(const Duration(seconds: 5));
      expect(errors, isEmpty);
      expect(partials, contains('今天'));
      expect(finals.last, '今天你好');

      await waitForCondition(
        () => received.length >= 4,
        timeout: const Duration(seconds: 5),
        reason: 'IAT frames',
      );
      final first = jsonDecode(received[0]) as Map<String, dynamic>;
      expect((first['common'] as Map)['app_id'], 'app-test');
      expect((first['business'] as Map)['language'], 'zh_cn');
      expect((first['business'] as Map)['dwa'], 'wpgs');
      expect((first['data'] as Map)['status'], 0);
      expect(
        base64.decode((first['data'] as Map)['audio'] as String).length,
        1280,
      );
      final second = jsonDecode(received[1]) as Map<String, dynamic>;
      expect((second['data'] as Map)['status'], 1);
      expect(
        base64.decode((second['data'] as Map)['audio'] as String).length,
        1280,
      );
      final residual = jsonDecode(received[2]) as Map<String, dynamic>;
      expect((residual['data'] as Map)['status'], 1);
      expect(
        base64.decode((residual['data'] as Map)['audio'] as String).length,
        100,
      );
      expect(received[3], '{"data":{"status":2}}');
    });

    test('handshake 401 auth and 403 clock skew map to distinct errors', () async {
      for (final entry in <int, String>{
        401: AsrErrorKeys.auth,
        403: AsrErrorKeys.clockSkew,
      }.entries) {
        final server = await FakeCloudWsServer.start(
          null,
          rejectStatus: entry.key,
        );
        addTearDown(server.close);
        final errors = <AsrProviderError>[];
        final completer = Completer<void>();
        final session = const AsrXfyunIatAdapter().openStream(
          _iatProfile(baseUrl: '${server.wsBase}/v2/iat'),
          _secret,
          AsrStreamOutput(
            onError: (error) {
              errors.add(error);
              if (!completer.isCompleted) completer.complete();
            },
          ),
        );
        addTearDown(() async {
          try {
            await session.close();
          } catch (_) {}
        });
        await completer.future.timeout(const Duration(seconds: 5));
        expect(errors.single.kind, AsrProviderErrorKind.auth, reason: '${entry.key}');
        expect(errors.single.userMessageKey, entry.value, reason: '${entry.key}');
      }
    });

    test('server code 10005 maps to auth without echoing body', () async {
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is String) {
            await connection.sendText(<String, Object?>{
              'code': 10005,
              'message': 'echo secret-test raw-body',
            });
          }
        });
      });
      addTearDown(wsServer.close);
      final errors = <AsrProviderError>[];
      final completer = Completer<void>();
      final session = const AsrXfyunIatAdapter().openStream(
        _iatProfile(baseUrl: '${wsServer.wsBase}/v2/iat'),
        _secret,
        AsrStreamOutput(
          onError: (error) {
            errors.add(error);
            if (!completer.isCompleted) completer.complete();
          },
        ),
      );
      addTearDown(() async {
        try {
          await session.close();
        } catch (_) {}
      });
      session.sendPcm16(_pcmFrame());
      await completer.future.timeout(const Duration(seconds: 5));
      expect(errors.single.kind, AsrProviderErrorKind.auth);
      expect(errors.single.userMessageKey, AsrErrorKeys.auth);
      expect(errors.single.toString(), isNot(contains('raw-body')));
      expect(errors.single.toString(), isNot(contains('secret-test')));
    });

    test('early active status=2 while not closing emits onFinal', () async {
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] != 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 1,
                'result': <String, Object?>{
                  'sn': 1,
                  'pgs': 'apd',
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': '提前'},
                      ],
                    },
                  ],
                },
              },
            });
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 2,
                  'pgs': 'apd',
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': '结束'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);
      final ready = Completer<void>();
      final finals = <String>[];
      final errors = <AsrProviderError>[];
      final session = const AsrXfyunIatAdapter().openStream(
        _iatProfile(
          baseUrl: '${wsServer.wsBase}/v2/iat',
          timeoutMs: 2000,
        ),
        _secret,
        AsrStreamOutput(
          onReady: () {
            if (!ready.isCompleted) ready.complete();
          },
          onFinal: finals.add,
          onError: errors.add,
        ),
      );
      addTearDown(() async {
        try {
          await (session as AsrCancellableStreamSession).cancel();
        } catch (_) {}
      });
      await wsServer.waitForConnections(1);
      await ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(_pcmFrame());
      await waitForCondition(
        () => finals.isNotEmpty,
        reason: 'early active final',
      );
      expect(finals, <String>['提前结束']);
      expect(errors, isEmpty);
    });

    test('failure of an old active segment awaiting its final is not swallowed', () async {
      var fakeNow = DateTime.utc(2026, 1, 1);
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (connection.index == 0 &&
              dataMap is Map &&
              dataMap['status'] == 2) {
            await connection.close();
          }
        });
      });
      addTearDown(wsServer.close);
      final ready = Completer<void>();
      final errors = <AsrProviderError>[];
      final adapter = AsrXfyunIatAdapter(now: () => fakeNow);
      final session = adapter.openStream(
        _iatProfile(
          baseUrl: '${wsServer.wsBase}/v2/iat',
          timeoutMs: 3000,
        ),
        _secret,
        AsrStreamOutput(
          onReady: () {
            if (!ready.isCompleted) ready.complete();
          },
          onError: errors.add,
        ),
      );
      addTearDown(() async {
        try {
          await (session as AsrCancellableStreamSession).cancel();
        } catch (_) {}
      });
      await wsServer.waitForConnections(1);
      await ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(_pcmFrame());
      await waitForCondition(
        () => wsServer.connections[0].messages.isNotEmpty,
        reason: 'first segment received audio',
      );
      fakeNow = fakeNow.add(const Duration(seconds: 45));
      session.sendPcm16(_pcmFrame(amplitude: 0));
      await wsServer.waitForConnections(2);
      fakeNow = fakeNow.add(const Duration(seconds: 5));
      for (var i = 0; i < 8; i++) {
        session.sendPcm16(_pcmFrame(amplitude: 0));
      }
      await waitForCondition(
        () => errors.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'old active segment failure surfaces',
      );
      expect(errors.single.kind, AsrProviderErrorKind.network);
      expect(errors.single.retryable, isTrue);
    });

    test('buildBatch/openStream invalid input fail closed', () {
      expect(
        () => const AsrXfyunIatAdapter().buildBatch(
          _iatProfile(),
          _secret,
          wav16k: Uint8List(0),
        ),
        throwsA(isA<AsrProviderException>()),
      );
      expect(
        () => const AsrXfyunIatAdapter().openStream(
          _iatProfile(baseUrl: 'file:///tmp/x'),
          _secret,
          const AsrStreamOutput(),
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });
  });

  group('IAT rotation integration with fake clock', () {
    test('pre-open, silence switch, fresh signed URL and segment final concat', () async {
      var fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 1,
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': 'seg${connection.index}'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);

      final adapter = AsrXfyunIatAdapter(
        now: () => fakeNow,
        rotationPolicy: const XfyunIatRotationPolicy(
          preOpenAfter: Duration(seconds: 1),
          switchMinElapsed: Duration(seconds: 2),
          silenceSwitch: Duration(milliseconds: 80),
          hardCut: Duration(seconds: 4),
        ),
      );
      final finals = <String>[];
      final errors = <AsrProviderError>[];
      final session = adapter.openStream(
        _iatProfile(baseUrl: '${wsServer.wsBase}/v2/iat'),
        _secret,
        AsrStreamOutput(
          onFinal: finals.add,
          onError: errors.add,
        ),
      );
      addTearDown(() async {
        try {
          await session.close();
        } catch (_) {}
      });
      await wsServer.waitForConnections(1);

      // Frame 1 at T+0: first status=0.
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 0);
      session.sendPcm16(_pcmFrame());
      // Frame 2 at T+1 s triggers pre-open and opens connection #2 fresh.
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 1);
      session.sendPcm16(_pcmFrame());
      await wsServer.waitForConnections(2);
      // Frames at T+2 s: still no switch without silence.
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 2);
      session.sendPcm16(_pcmFrame());
      // Two silent frames (80 ms) at T+2 s trigger switch.
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 2);
      session.sendPcm16(_pcmFrame(amplitude: 0));
      session.sendPcm16(_pcmFrame(amplitude: 0));
      // Wait until second connection receives its first frame.
      await waitForCondition(
        () => wsServer.connections.length >= 2 &&
            _connectionMessages(wsServer.connections[1]).isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'pre-opened segment receives switched frame',
      );
      final firstConnection = wsServer.connections[0];
      final secondConnection = wsServer.connections[1];
      expect(
        firstConnection.uri.queryParameters['date'],
        isNot(secondConnection.uri.queryParameters['date']),
        reason: 'handshake URL is re-signed with the new time',
      );
      expect(
        firstConnection.uri.queryParameters['authorization'],
        isNot(secondConnection.uri.queryParameters['authorization']),
      );
      // Close active segment; both final responses should concatenate.
      await session.close().timeout(const Duration(seconds: 5));
      expect(errors, isEmpty);
      expect(finals.last, 'seg0seg1');
      final firstMessages = _connectionMessages(firstConnection);
      final lastFirst = jsonDecode(firstMessages.last as String) as Map<String, dynamic>;
      expect((lastFirst['data'] as Map)['status'], 2);
      final secondMessages = _connectionMessages(secondConnection);
      final firstSecond = jsonDecode(secondMessages.first as String) as Map<String, dynamic>;
      expect((firstSecond['data'] as Map)['status'], 0);
    });

    test('hard cut at T+58 s equivalent switches without silence', () async {
      var fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 1,
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': 'part${connection.index}'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);

      final adapter = AsrXfyunIatAdapter(
        now: () => fakeNow,
        rotationPolicy: const XfyunIatRotationPolicy(
          preOpenAfter: Duration(seconds: 1),
          switchMinElapsed: Duration(seconds: 2),
          silenceSwitch: Duration(milliseconds: 9999),
          hardCut: Duration(seconds: 5),
        ),
      );
      final finals = <String>[];
      final errors = <AsrProviderError>[];
      final session = adapter.openStream(
        _iatProfile(baseUrl: '${wsServer.wsBase}/v2/iat'),
        _secret,
        AsrStreamOutput(onFinal: finals.add, onError: errors.add),
      );
      addTearDown(() async {
        try {
          await session.close();
        } catch (_) {}
      });
      await wsServer.waitForConnections(1);
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 0);
      session.sendPcm16(_pcmFrame());
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 1);
      session.sendPcm16(_pcmFrame());
      await wsServer.waitForConnections(2);
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 3);
      session.sendPcm16(_pcmFrame());
      // No silence, still no switch before hard cut.
      expect(_connectionMessages(wsServer.connections[1]), isEmpty);
      fakeNow = DateTime.utc(2026, 1, 1, 0, 0, 5);
      session.sendPcm16(_pcmFrame());
      await waitForCondition(
        () => _connectionMessages(wsServer.connections[1]).isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'hard cut frame moves to next segment',
      );
      await session.close().timeout(const Duration(seconds: 5));
      expect(errors, isEmpty);
      expect(finals.last, 'part0part1');
      final firstMessages = _connectionMessages(wsServer.connections[0]);
      expect(
        ((jsonDecode(firstMessages.last as String) as Map)['data'] as Map)['status'],
        2,
      );
    });
  });

  group('IAT cancellation', () {
    test('transcribePcm16k abort cancels promptly without waiting for server final', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((_) {});
      });
      addTearDown(ws.close);
      final preAborted = AsrRequestAbort()..abort();
      await expectLater(
        const AsrXfyunIatAdapter().transcribePcm16k(
          _iatProfile(baseUrl: '${ws.wsBase}/v2/iat'),
          _secret,
          _pcmFrame(),
          timeout: const Duration(seconds: 5),
          abort: preAborted,
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(ws.connections, isEmpty);

      final abort = AsrRequestAbort();
      final future = const AsrXfyunIatAdapter().transcribePcm16k(
        _iatProfile(baseUrl: '${ws.wsBase}/v2/iat'),
        _secret,
        _pcmFrame(),
        timeout: const Duration(seconds: 5),
        abort: abort,
      );
      await ws.waitForConnections(1);
      await waitForCondition(
        () => ws.connections.single.messages.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'IAT stream receives audio before cancel',
      );
      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(future, throwsA(isA<AsrRequestCancelledException>()));
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'abort must not wait for the final timeout',
      );
    });
  });

  group('LFASR adapter', () {
    test('metadata, schema, upload/getResult request wire and golden signa', () {
      final adapter = AsrXfyunLfasrAdapter(
        now: () => DateTime.fromMillisecondsSinceEpoch(1512041814 * 1000, isUtc: true),
      );
      final profile = _lfasrProfile();
      expect(adapter.id, AsrProviderIds.xfyunLfasr);
      expect(adapter.plan(profile), AsrPreparationPlan.none);
      expect(adapter.capabilities.supportsBatch, isTrue);
      expect(adapter.capabilities.supportsStream, isFalse);
      expect(
        adapter.secretSchema.requiredFields(profile),
        {AsrSecretFields.appId, AsrSecretFields.apiSecret},
      );
      expect(
        adapter.secretSchema.allowedFields(profile),
        contains(AsrSecretFields.apiKey),
      );
      final wav = _wav16k(2);
      final upload = adapter.buildUploadRequest(
        profile,
        const AsrSecretBundle(
          appId: '595f23df',
          apiSecret: 'd9f4aa7ea6d94faca62cd88a28fd5234',
        ),
        wav16k: wav,
        fileName: 'sample.wav',
      );
      expect(upload.method, 'POST');
      expect(upload.uri.host, 'raasr.xfyun.cn');
      expect(upload.uri.path, '/v2/api/upload');
      expect(upload.contentType, 'application/octet-stream');
      expect(upload.bodyBytes, wav);
      final query = upload.uri.queryParameters;
      expect(query['appId'], '595f23df');
      expect(query['ts'], '1512041814');
      expect(query['signa'], 'IrrzsJeOFk1NGfJHW6SkHUoN9CU=');
      expect(query['fileSize'], '${wav.length}');
      expect(query['fileName'], 'sample.wav');
      expect(query['duration'], '2000');
      expect(query['audioMode'], 'fileStream');
      expect(query['language'], 'autodialect');

      final result = adapter.buildGetResultRequest(
        profile,
        const AsrSecretBundle(
          appId: '595f23df',
          apiSecret: 'd9f4aa7ea6d94faca62cd88a28fd5234',
        ),
        orderId: 'order-1',
      );
      expect(result.uri.path, '/v2/api/getResult');
      expect(result.uri.queryParameters['orderId'], 'order-1');
      expect(result.uri.queryParameters['signa'], 'IrrzsJeOFk1NGfJHW6SkHUoN9CU=');
    });

    test('parse upload/result responses and lattice/json_1best text', () {
      const adapter = AsrXfyunLfasrAdapter();
      expect(
        adapter.parseUploadResponse(
          200,
          const {},
          '{"code":"000000","data":"order-1"}',
        ),
        'order-1',
      );
      expect(
        adapter.parseUploadResponse(
          200,
          const {},
          '{"code":0,"data":{"orderId":"order-2"}}',
        ),
        'order-2',
      );
      AsrProviderException? failure;
      try {
        adapter.parseUploadResponse(
          200,
          const {},
          '{"code":"10105","desc":"raw secret echo"}',
        );
      } on AsrProviderException catch (error) {
        failure = error;
      }
      expect(failure, isNotNull);
      expect(failure!.error.kind, AsrProviderErrorKind.notEnabled);
      expect(failure.error.userMessageKey, AsrErrorKeys.notEnabled);
      expect(failure.error.toString(), isNot(contains('raw secret echo')));

      final orderResult = jsonEncode(<String, Object?>{
        'lattice': <Object?>[
          <String, Object?>{
            'json_1best': jsonEncode(<String, Object?>{
              'st': <String, Object?>{
                'rt': <Object?>[
                  <String, Object?>{
                    'ws': <Object?>[
                      <String, Object?>{
                        'cw': <Object?>[
                          <String, Object?>{'w': '你'},
                          <String, Object?>{'w': '好'},
                        ],
                      },
                    ],
                  },
                ],
              },
            }),
          },
        ],
      });
      final completed = adapter.parseResultResponse(
        200,
        const {},
        jsonEncode(<String, Object?>{
          'code': '000000',
          'data': <String, Object?>{
            'orderInfo': <String, Object?>{'status': 4},
            'orderResult': orderResult,
          },
        }),
      );
      expect(completed.isCompleted, isTrue);
      expect(completed.text, '你好');
      expect(
        adapter.parseBatchResponse(
          200,
          const {},
          jsonEncode(<String, Object?>{
            'code': '000000',
            'data': <String, Object?>{
              'orderInfo': <String, Object?>{'status': 4},
              'orderResult': orderResult,
            },
          }),
        ),
        '你好',
      );
      final processing = adapter.parseResultResponse(
        200,
        const {},
        '{"code":"000000","data":{"orderInfo":{"status":3}}}',
      );
      expect(processing.isCompleted, isFalse);
      expect(processing.isFailed, isFalse);
      final failed = adapter.parseResultResponse(
        200,
        const {},
        '{"code":"000000","data":{"orderInfo":{"status":-1}}}',
      );
      expect(failed.isFailed, isTrue);
      expect(failed.isCompleted, isFalse);

      final direct = adapter.parseResultResponse(
        200,
        const {},
        jsonEncode(<String, Object?>{
          'code': '000000',
          'data': <String, Object?>{
            'orderInfo': <String, Object?>{'status': 4},
            'orderResult': <String, Object?>{
              'st': <String, Object?>{
                'rt': <Object?>[
                  <String, Object?>{
                    'ws': <Object?>[
                      <String, Object?>{
                        'cw': <Object?>[
                          <String, Object?>{'w': '直接文本'},
                        ],
                      },
                    ],
                  },
                ],
              },
            },
          },
        }),
      );
      expect(direct.text, '直接文本');
      expect(
        () => const AsrXfyunLfasrAdapter().openStream(
          _lfasrProfile(),
          _secret,
          const AsrStreamOutput(),
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });

    test('WAV helpers strip header, parse duration and split segments', () {
      final wav = _wav16k(2, amplitude: 500);
      expect(wav.length, 44 + 64000);
      expect(xfyunWavDurationMs(wav), 2000);
      final pcm = xfyunExtractWavPcm16k(wav);
      expect(pcm.length, 64000);
      expect(pcm.first, wav[44]);
      final raw = Uint8List.fromList(<int>[1, 2, 3]);
      expect(xfyunExtractWavPcm16k(raw), raw);
      final longPcm = Uint8List(16000 * 2 * 12);
      final segments = splitPcm16kForIat(longPcm, maxSeconds: 5);
      expect(segments, hasLength(3));
      expect(
        segments.fold<int>(0, (sum, segment) => sum + segment.length),
        longPcm.length,
      );
    });

    test('transcribeFile auto picks IAT for <=55s, LFASR poll for longer', () async {
      // <=55s auto path: no HTTP request, one IAT WS handshake.
      final httpForShort = await _FakeLfasrHttp.start(
        uploadJson: '{"code":"000000","data":"should-not-be-used"}',
        resultJsonSequence: const <String>[],
      );
      addTearDown(httpForShort.close);
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 1,
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': 'via-iat'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);
      final lfasr = const AsrXfyunLfasrAdapter();
      final shortResult = await lfasr.transcribeFile(
        _lfasrProfile(
          baseUrl: 'http://127.0.0.1:${httpForShort.port}',
          options: <String, Object?>{
            'fileMode': 'auto',
            'iatBaseUrl': '${wsServer.wsBase}/v2/iat',
          },
        ),
        _secret,
        _wav16k(1),
        pollInterval: Duration.zero,
      );
      expect(shortResult.text, 'via-iat');
      expect(shortResult.usedIatFallback, isFalse);
      expect(httpForShort.requests, isEmpty);
      expect(wsServer.connections, hasLength(1));

      // >55s auto path: upload + getResult polling over HTTP.
      final http = await _FakeLfasrHttp.start(
        uploadJson: '{"code":"000000","data":"order-long"}',
        resultJsonSequence: <String>[
          '{"code":"000000","data":{"orderInfo":{"status":3}}}',
          jsonEncode(<String, Object?>{
            'code': '000000',
            'data': <String, Object?>{
              'orderInfo': <String, Object?>{'status': 4},
              'orderResult': <String, Object?>{
                'st': <String, Object?>{
                  'rt': <Object?>[
                    <String, Object?>{
                      'ws': <Object?>[
                        <String, Object?>{
                          'cw': <Object?>[
                            <String, Object?>{'w': '长文件文本'},
                          ],
                        },
                      ],
                    },
                  ],
                },
              },
            },
          }),
        ],
      );
      addTearDown(http.close);
      final longResult = await lfasr.transcribeFile(
        _lfasrProfile(baseUrl: 'http://127.0.0.1:${http.port}'),
        _secret,
        _wav16k(56),
        pollInterval: Duration.zero,
        maxPollCount: 5,
      );
      expect(longResult.text, '长文件文本');
      expect(longResult.usedIatFallback, isFalse);
      expect(http.requests.toList().map((r) => r.uri.path).toList(), [
        '/v2/api/upload',
        '/v2/api/getResult',
        '/v2/api/getResult',
      ]);
      expect(http.requests.first.method, 'POST');
      expect(http.requests.first.uri.queryParameters['audioMode'], 'fileStream');
      expect(http.requests.first.bodyBytes.length, 44 + 16000 * 2 * 56);
      expect(http.requests[1].uri.queryParameters['orderId'], 'order-long');
      expect(http.requests[1].uri.queryParameters['signa'], isNotEmpty);
    });

    test('LFASR 10105/11200 in auto falls back to segmented IAT with notice', () async {
      final http = await _FakeLfasrHttp.start(
        uploadJson: '{"code":"10105","message":"not enabled"}',
        resultJsonSequence: const <String>[],
      );
      addTearDown(http.close);
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 1,
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': 'fallback${connection.index}'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      });
      addTearDown(wsServer.close);
      final notices = <String>[];
      final result = await const AsrXfyunLfasrAdapter().transcribeFile(
        _lfasrProfile(
          baseUrl: 'http://127.0.0.1:${http.port}',
          options: <String, Object?>{
            'fileMode': 'auto',
            'iatBaseUrl': '${wsServer.wsBase}/v2/iat',
          },
        ),
        _secret,
        _wav16k(60),
        pollInterval: Duration.zero,
        onNotice: notices.add,
      );
      expect(result.text, 'fallback0fallback1');
      expect(result.usedIatFallback, isTrue);
      expect(result.noticeKey, AsrXfyunLfasrAdapter.fallbackIatNoticeKey);
      expect(notices, [AsrXfyunLfasrAdapter.fallbackIatNoticeKey]);
      // IAT fallback for 60 s splits into at least two ≤55 s segments.
      expect(wsServer.connections.length, greaterThanOrEqualTo(2));
    });

    test('transcribeFile abort cancels pre-aborted and mid-poll promptly', () async {
      final http = await _FakeLfasrHttp.start(
        uploadJson: '{"code":"000000","data":"order-abort"}',
        resultJsonSequence: const <String>[
          '{"code":"000000","data":{"orderInfo":{"status":3}}}',
        ],
      );
      addTearDown(http.close);
      final preAborted = AsrRequestAbort()..abort();
      await expectLater(
        const AsrXfyunLfasrAdapter().transcribeFile(
          _lfasrProfile(baseUrl: 'http://127.0.0.1:${http.port}'),
          _secret,
          _wav16k(56),
          abort: preAborted,
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(http.requests, isEmpty);

      final abort = AsrRequestAbort();
      final future = const AsrXfyunLfasrAdapter().transcribeFile(
        _lfasrProfile(baseUrl: 'http://127.0.0.1:${http.port}'),
        _secret,
        _wav16k(56),
        pollInterval: const Duration(seconds: 10),
        abort: abort,
      );
      await waitForCondition(
        () => http.requests.any((r) => r.uri.path == '/v2/api/getResult'),
        timeout: const Duration(seconds: 5),
        reason: 'LFASR reaches getResult polling before cancel',
      );
      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(future, throwsA(isA<AsrRequestCancelledException>()));
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    });
  });
}

List<Object?> _connectionMessages(FakeCloudWsConnection connection) =>
    connection.messages;
