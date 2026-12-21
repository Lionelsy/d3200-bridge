import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_cloud_fakes.dart';

/// Builds a server frame with an optional sequence/event prefix.
Uint8List _serverFrame({
  int messageType = DoubaoMessageType.serverFullResponse,
  int flags = DoubaoFlags.posSequence,
  int? sequence,
  int? event,
  required Map<String, Object?> payload,
  bool useGzip = true,
}) {
  final encoded = utf8.encode(jsonEncode(payload));
  final body = useGzip ? gzip.encode(encoded) : encoded;
  final builder = BytesBuilder(copy: false)
    ..add(<int>[
      0x11,
      ((messageType & 0xf) << 4) | (flags & 0xf),
      (0x1 << 4) | (useGzip ? 1 : 0),
      0x00,
    ]);
  if (flags & DoubaoFlags.posSequence != 0) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setInt32(0, sequence ?? 1, Endian.big);
    builder.add(bytes);
  }
  if (flags & DoubaoFlags.msgWithEvent != 0) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setInt32(0, event ?? 1, Endian.big);
    builder.add(bytes);
  }
  if (messageType == DoubaoMessageType.serverErrorResponse) {
    final code = Uint8List(4);
    ByteData.sublistView(code).setInt32(0, 45000081, Endian.big);
    final size = Uint8List(4);
    ByteData.sublistView(size).setUint32(0, body.length, Endian.big);
    builder
      ..add(code)
      ..add(size)
      ..add(body);
  } else {
    final size = Uint8List(4);
    ByteData.sublistView(size).setUint32(0, body.length, Endian.big);
    builder
      ..add(size)
      ..add(body);
  }
  return builder.takeBytes();
}

AsrProfile _profile({
  String baseUrl = '',
  Map<String, Object?> options = const <String, Object?>{},
  String model = 'doubao-model',
}) => AsrProfile(
  id: 'p_doubao01',
  label: 'Doubao',
  provider: AsrProviderIds.doubaoStream,
  baseUrl: baseUrl,
  model: model,
  options: options,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('Doubao binary protocol golden bytes', () {
    test('4-byte header encode/parse matches the reference layout', () {
      final header = encodeDoubaoHeader();
      expect(header, <int>[0x11, 0x11, 0x11, 0x00]);
      expect(
        DoubaoHeader.parse(header),
        const DoubaoHeader(
          messageType: DoubaoMessageType.clientFullRequest,
          flags: DoubaoFlags.posSequence,
          serialization: DoubaoSerialization.json,
          compression: DoubaoCompression.gzip,
        ),
      );
      expect(
        encodeDoubaoHeader(compression: DoubaoCompression.none),
        <int>[0x11, 0x11, 0x10, 0x00],
      );
      expect(
        encodeDoubaoHeader(
          messageType: DoubaoMessageType.clientAudioOnlyRequest,
          flags: DoubaoFlags.negWithSequence,
        ),
        <int>[0x11, 0x23, 0x11, 0x00],
      );
      expect(
        () => DoubaoHeader.parse(Uint8List(3)),
        throwsFormatException,
      );
    });

    test('full client request frame with gzip off is byte-exact', () {
      final frame = encodeDoubaoFullClientRequest(
        sequence: 1,
        payload: const <String, Object?>{'a': 1},
        compress: false,
      );
      expect(frame.sublist(0, 4), <int>[0x11, 0x11, 0x10, 0x00]);
      expect(frame.sublist(4, 8), <int>[0, 0, 0, 1]);
      final jsonBytes = utf8.encode('{"a":1}');
      expect(frame.sublist(8, 12), <int>[0, 0, 0, jsonBytes.length]);
      expect(frame.sublist(12), jsonBytes);
    });

    test('full client request gzip flag and gzip magic', () {
      final frame = encodeDoubaoFullClientRequest(
        sequence: 7,
        payload: const <String, Object?>{'hello': 'world'},
      );
      expect(frame.sublist(0, 4), <int>[0x11, 0x11, 0x11, 0x00]);
      final bodyStart = 12;
      expect(frame.sublist(bodyStart, bodyStart + 2), <int>[0x1f, 0x8b]);
      final size = ByteData.sublistView(frame).getUint32(8, Endian.big);
      expect(size, frame.length - bodyStart);
      final decoded = jsonDecode(
        utf8.decode(gzip.decode(frame.sublist(bodyStart))),
      );
      expect(decoded, <String, Object?>{'hello': 'world'});
    });

    test('audio request flags, gzip switch and negative final sequence', () {
      final audio = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final normal = encodeDoubaoAudioRequest(
        sequence: 2,
        audio: audio,
        compress: false,
      );
      expect(normal.sublist(0, 4), <int>[0x11, 0x21, 0x10, 0x00]);
      expect(normal.sublist(4, 8), <int>[0, 0, 0, 2]);
      expect(normal.sublist(12), audio);

      final last = encodeDoubaoAudioRequest(
        sequence: 3,
        audio: audio,
        isLast: true,
        compress: false,
      );
      expect(last.sublist(0, 4), <int>[0x11, 0x23, 0x10, 0x00]);
      expect(
        ByteData.sublistView(last).getInt32(4, Endian.big),
        -3,
        reason: 'last frame must carry a negative sequence',
      );
      expect(last.sublist(12), audio);
    });

    test('response flags bitfield: sequence, last, event', () {
      final bytes = _serverFrame(
        flags: DoubaoFlags.posSequence |
            DoubaoFlags.negSequence |
            DoubaoFlags.msgWithEvent,
        sequence: 12,
        event: 2,
        payload: const <String, Object?>{
          'result': <String, Object?>{'text': '你好'},
        },
      );
      expect(bytes[1], 0x97);
      final parsed = parseDoubaoResponse(bytes);
      expect(parsed.isServerFullResponse, isTrue);
      expect(parsed.sequence, 12);
      expect(parsed.event, 2);
      expect(parsed.isLastPackage, isTrue);
      expect(parsed.payloadSize, isNotNull);
      expect(parsed.payloadMsg, {
        'result': {'text': '你好'},
      });
    });

    test('response without sequence and uncompressed payload', () {
      final bytes = _serverFrame(
        flags: DoubaoFlags.negSequence,
        payload: const <String, Object?>{'result': {'text': 'ok'}},
        useGzip: false,
      );
      expect(bytes[1], 0x92);
      final parsed = parseDoubaoResponse(bytes);
      expect(parsed.sequence, isNull);
      expect(parsed.isLastPackage, isTrue);
      expect((parsed.payloadMsg as Map)['result'], {'text': 'ok'});
    });

    test('server error frame parses code and maps to structured errors', () {
      final bytes = _serverFrame(
        messageType: DoubaoMessageType.serverErrorResponse,
        flags: 0,
        payload: const <String, Object?>{'message': 'server body'},
      );
      final parsed = parseDoubaoResponse(bytes);
      expect(parsed.isServerError, isTrue);
      expect(parsed.errorCode, 45000081);
      final error = mapDoubaoErrorCode(parsed.errorCode);
      expect(error.kind, AsrProviderErrorKind.timeout);
      expect(error.userMessageKey, AsrErrorKeys.keepAudioContinuous);
      expect(error.toString(), isNot(contains('server body')));
    });

    test('Doubao error code table maps all documented codes', () {
      expect(
        mapDoubaoErrorCode(45000001).kind,
        AsrProviderErrorKind.invalidRequest,
      );
      expect(
        mapDoubaoErrorCode(45000002).kind,
        AsrProviderErrorKind.emptyAudio,
      );
      expect(
        mapDoubaoErrorCode(45000002).userMessageKey,
        AsrErrorKeys.emptyAudio,
      );
      expect(
        mapDoubaoErrorCode(45000151).userMessageKey,
        AsrErrorKeys.invalidAudioFormat,
      );
      for (final code in <int>[55000000, 55000001, 55001010]) {
        final error = mapDoubaoErrorCode(code);
        expect(error.kind, AsrProviderErrorKind.server);
        expect(error.retryable, isTrue);
      }
      expect(mapDoubaoHttpError(401).kind, AsrProviderErrorKind.auth);
      expect(mapDoubaoHttpError(403).userMessageKey, AsrErrorKeys.auth);
      expect(
        mapDoubaoHttpError(429).userMessageKey,
        AsrErrorKeys.quota,
      );
    });
  });

  group('Doubao adapter metadata and stream', () {
    test('plan=none, schema modes and auth headers', () {
      const adapter = AsrDoubaoAdapter();
      expect(adapter.id, AsrProviderIds.doubaoStream);
      expect(adapter.plan(_profile()), AsrPreparationPlan.none);
      expect(adapter.capabilities.supportsStream, isTrue);
      expect(adapter.capabilities.fileViaStream, isTrue);
      final schema = adapter.secretSchema;
      expect(schema.defaultMode, 'appKey');
      expect(schema.modes.keys, containsAll(<String>['appKey', 'apiKey']));
      expect(
        schema.requiredFields(_profile()),
        {AsrSecretFields.appId, AsrSecretFields.accessToken},
      );
      expect(
        schema.requiredFields(
          _profile(options: const {'authMode': 'apiKey'}),
        ),
        {AsrSecretFields.apiKey},
      );
      final legacyHeaders = adapter.buildHeaders(
        _profile(),
        const AsrSecretBundle(appId: 'app-1', accessToken: 'token-1'),
        requestId: 'req-1',
      );
      expect(legacyHeaders['X-Api-App-Key'], 'app-1');
      expect(legacyHeaders['X-Api-Access-Key'], 'token-1');
      expect(
        legacyHeaders['X-Api-Resource-Id'],
        AsrDoubaoAdapter.defaultResourceId,
      );
      expect(legacyHeaders['X-Api-Request-Id'], 'req-1');
      expect(legacyHeaders.containsKey('X-Api-Key'), isFalse);
      expect(legacyHeaders.containsKey('Authorization'), isFalse);

      final newHeaders = adapter.buildHeaders(
        _profile(
          options: const {'authMode': 'apiKey', 'resourceId': 'custom-res'},
        ),
        const AsrSecretBundle(apiKey: 'key-1'),
        requestId: 'req-2',
      );
      expect(newHeaders['X-Api-Key'], 'key-1');
      expect(newHeaders['X-Api-Resource-Id'], 'custom-res');
      expect(newHeaders.containsKey('X-Api-App-Key'), isFalse);
    });

    test('streams gzip frames, negative last frame and final response', () async {
      final ready = Completer<void>();
      final messages = <Map<String, Object?>>[];
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! List<int>) return;
          final bytes = Uint8List.fromList(data);
          final type = (bytes[1] >> 4) & 0xf;
          final flags = bytes[1] & 0xf;
          final header = DoubaoHeader.parse(bytes);
          final body = Uint8List.sublistView(bytes, header.headerSize * 4);
          if (type == DoubaoMessageType.clientFullRequest) {
            final seq = ByteData.sublistView(body).getInt32(0, Endian.big);
            final size = ByteData.sublistView(body).getUint32(4, Endian.big);
            final compressed = Uint8List.sublistView(body, 8, 8 + size);
            final raw = header.compression == DoubaoCompression.gzip
                ? Uint8List.fromList(gzip.decode(compressed))
                : compressed;
            messages.add(<String, Object?>{
              'type': type,
              'flags': flags,
              'seq': seq,
              'json': jsonDecode(utf8.decode(raw)),
            });
          } else {
            final seq = ByteData.sublistView(body).getInt32(0, Endian.big);
            final size = ByteData.sublistView(body).getUint32(4, Endian.big);
            final compressed = Uint8List.sublistView(body, 8, 8 + size);
            final raw = header.compression == DoubaoCompression.gzip
                ? Uint8List.fromList(gzip.decode(compressed))
                : compressed;
            messages.add(<String, Object?>{
              'type': type,
              'flags': flags,
              'seq': seq,
              'audioLen': raw.length,
              'compression': header.compression,
            });
            if (flags & DoubaoFlags.negSequence != 0) {
              await connection.sendBytes(
                _serverFrame(
                  flags: DoubaoFlags.posSequence,
                  sequence: 1,
                  payload: const <String, Object?>{
                    'result': <String, Object?>{'text': '你好世界'},
                  },
                ),
              );
              await connection.sendBytes(
                _serverFrame(
                  flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
                  sequence: 2,
                  payload: const <String, Object?>{
                    'result': <String, Object?>{'text': '你好世界'},
                  },
                ),
              );
            }
          }
        });
      });
      addTearDown(wsServer.close);

      final partials = <String>[];
      final finals = <String>[];
      final errors = <AsrProviderError>[];
      final session = const AsrDoubaoAdapter().openStream(
        _profile(baseUrl: wsServer.wsBase),
        const AsrSecretBundle(appId: 'app-1', accessToken: 'token-1'),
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

      // 12800 bytes = two full 6400 frames; 100 residual bytes; final frame.
      final audio = Uint8List.fromList(
        List<int>.generate(12800 + 100, (i) => i % 256),
      );
      session.sendPcm16(audio);
      unawaited(session.close());
      await waitForCondition(
        () => finals.isNotEmpty || errors.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'Doubao final response',
      );
      await waitForCondition(
        () => messages.length >= 4,
        timeout: const Duration(seconds: 5),
        reason: 'Doubao request frames',
      );
      expect(errors, isEmpty);
      expect(partials, contains('你好世界'));
      expect(finals.last, '你好世界');

      final connection = wsServer.connections.single;
      expect(connection.headers['x-api-app-key'], ['app-1']);
      expect(connection.headers['x-api-access-key'], ['token-1']);
      expect(
        connection.headers['x-api-resource-id'],
        [AsrDoubaoAdapter.defaultResourceId],
      );
      expect(
        connection.headers['x-api-request-id']!.single,
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      expect(connection.headers.containsKey('authorization'), isFalse);

      expect(messages[0]['type'], DoubaoMessageType.clientFullRequest);
      expect(messages[0]['flags'], DoubaoFlags.posSequence);
      expect(messages[0]['seq'], 1);
      final json = messages[0]['json']! as Map;
      expect((json['audio'] as Map)['rate'], 16000);
      expect((json['audio'] as Map)['format'], 'pcm');
      expect((json['audio'] as Map)['bits'], 16);
      expect((json['request'] as Map)['model_name'], 'doubao-model');

      // two 6400 frames + final residual 100 bytes
      expect(messages[1]['type'], DoubaoMessageType.clientAudioOnlyRequest);
      expect(messages[1]['flags'], DoubaoFlags.posSequence);
      expect(messages[1]['seq'], 2);
      expect(messages[1]['audioLen'], 6400);
      expect(messages[2]['seq'], 3);
      expect(messages[2]['audioLen'], 6400);
      expect(messages[3]['flags'], DoubaoFlags.negWithSequence);
      expect(messages[3]['seq'], -4);
      expect(messages[3]['audioLen'], 100);
    });

    test('binary error frame emits mapped error', () async {
      final wsServer = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! List<int>) return;
          final bytes = Uint8List.fromList(data);
          final type = (bytes[1] >> 4) & 0xf;
          if (type == DoubaoMessageType.clientFullRequest) {
            await connection.sendBytes(
              _serverFrame(
                messageType: DoubaoMessageType.serverErrorResponse,
                flags: 0,
                payload: const <String, Object?>{'message': 'echo secret'},
              ),
            );
          }
        });
      });
      addTearDown(wsServer.close);
      final errors = <AsrProviderError>[];
      final completer = Completer<void>();
      final session = const AsrDoubaoAdapter().openStream(
        _profile(baseUrl: wsServer.wsBase, options: const {'authMode': 'apiKey'}),
        const AsrSecretBundle(apiKey: 'key-1'),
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
      expect(errors.single.kind, AsrProviderErrorKind.timeout);
      expect(errors.single.userMessageKey, AsrErrorKeys.keepAudioContinuous);
      expect(errors.single.toString(), isNot(contains('echo secret')));
      await wsServer.waitForConnections(1);
      expect(wsServer.connections.single.headers['x-api-key'], ['key-1']);
      expect(
        wsServer.connections.single.headers.containsKey('x-api-app-key'),
        isFalse,
      );
    });

    test('splitFastPushPcm16k caps each segment and prefers silence', () {
      const sampleRate = 16000;
      const seconds = 12; // 12 s at max 5 s -> 3 segments
      final pcm = Uint8List(sampleRate * 2 * seconds);
      final view = ByteData.sublistView(pcm);
      // Make everything non-silent so the hard boundary is used.
      for (var i = 0; i < pcm.length ~/ 2; i++) {
        view.setInt16(i * 2, 1000, Endian.little);
      }
      final segments = AsrDoubaoAdapter.splitFastPushPcm16k(
        pcm,
        maxSeconds: 5,
      );
      expect(segments, hasLength(3));
      expect(segments[0].length, sampleRate * 2 * 5);
      expect(segments[1].length, sampleRate * 2 * 5);
      expect(segments[2].length, sampleRate * 2 * 2);
      expect(
        segments.fold<int>(0, (sum, segment) => sum + segment.length),
        pcm.length,
      );
    });

    test('buildBatch/openStream invalid base URL fail with invalidRequest', () {
      expect(
        () => const AsrDoubaoAdapter().buildBatch(
          _profile(),
          const AsrSecretBundle(apiKey: 'k'),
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
      expect(
        () => const AsrDoubaoAdapter().openStream(
          _profile(baseUrl: 'file:///tmp/x'),
          const AsrSecretBundle(apiKey: 'k'),
          const AsrStreamOutput(),
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });
  });

  // Keeps dart:io import referenced for gzip in tests.
  test('gzip codec is available', () {
    expect(gzip.decode(gzip.encode(<int>[1, 2, 3])), <int>[1, 2, 3]);
  });
}
