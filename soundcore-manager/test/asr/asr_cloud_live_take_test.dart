// Track D: live take integration for cloud provider profiles.
//
// Exercises AsrService.startTake/stopTake with active doubaoStream, xfyunIat
// and xfyunLfasr profiles against loopback fakes (FakePcmTap + FakeCloudWsServer
// / fake LFASR HTTP). Covers 48k→16k forwarding, provider headers/URL signing,
// partial/final events, LFASR batch-on-stop, and the LFASR+IAT-key stream map.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_protocol.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_cloud_fakes.dart';
import '../support/asr_fakes.dart';

Uint8List _doubaoServerFrame({
  int messageType = DoubaoMessageType.serverFullResponse,
  int flags = DoubaoFlags.posSequence,
  int? sequence,
  int? errorCode,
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
  if (messageType == DoubaoMessageType.serverErrorResponse) {
    final code = Uint8List(4);
    ByteData.sublistView(code).setInt32(0, errorCode ?? 45000081, Endian.big);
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
        (
          method: request.method,
          uri: request.uri,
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
  final List<({String method, Uri uri, Uint8List bodyBytes})> requests =
      <({String method, Uri uri, Uint8List bodyBytes})>[];
  int get port => _server.port;
  Future<void> close() => _server.close(force: true);
}

class _LiveHarness {
  _LiveHarness(this.service, this.tap, this.dir) {
    _sub = service.events.listen(events.add);
  }

  final AsrService service;
  final FakePcmTap tap;
  final Directory dir;
  final List<AsrEvent> events = <AsrEvent>[];
  StreamSubscription<AsrEvent>? _sub;

  List<AsrEvent> get partials =>
      events.where((event) => event.isPartial).toList(growable: false);
  List<AsrEvent> get finals =>
      events.where((event) => event.isFinal).toList(growable: false);
  List<AsrEvent> get errors =>
      events.where((event) => event.isError).toList(growable: false);

  Future<AsrEvent> nextFinal({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isFinal).timeout(timeout);

  Future<void> dispose() async {
    await _sub?.cancel();
    await service.dispose();
    await tap.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}

Future<_LiveHarness> _boot({
  required AsrProfile profile,
  required AsrSecretBundle secret,
  AsrHttpClient? httpClient,
  Duration finalTimeout = const Duration(seconds: 2),
}) async {
  final dir = await Directory.systemTemp.createTemp('anker_cloud_live_');
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(dir.path, 'asr_secret_save.json'),
  );
  final store = AsrProfileStore(
    fileResolver: () async => File(p.join(dir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(dir.path, 'asr_settings.json')),
  );
  final memory = MemoryAsrSecretBundleStore();
  await memory.write(secret);
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final tap = await FakePcmTap.start();
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: httpClient,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: memory,
    pcmPort: tap.port,
    tailDrain: Duration.zero,
    finalTimeout: finalTimeout,
    connectTimeout: const Duration(seconds: 2),
    logSink: (_) {},
  );
  final harness = _LiveHarness(service, tap, dir);
  addTearDown(harness.dispose);
  await service.loadSettings();
  final availability = await service.probe();
  expect(availability.available, isTrue, reason: availability.reason);
  service.start();
  await waitUntil(
    () => service.health.value == AsrServiceHealth.ready,
    reason: 'cloud profile service ready',
  );
  return harness;
}

AsrProfile _profile({
  required String id,
  required String provider,
  required String baseUrl,
  int timeoutMs = 5000,
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: provider,
  provider: provider,
  baseUrl: baseUrl,
  timeoutMs: timeoutMs,
  options: options,
  secretRef: 'memory:$id',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('doubaoStream live take forwards 16k PCM and emits partial/final', () async {
    final frames = <Map<String, Object?>>[];
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! List<int>) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        final header = DoubaoHeader.parse(bytes);
        final body = Uint8List.sublistView(bytes, header.headerSize * 4);
        final view = ByteData.sublistView(body);
        final seq = view.getInt32(0, Endian.big);
        final size = view.getUint32(4, Endian.big);
        final compressed = Uint8List.sublistView(body, 8, 8 + size);
        final raw = header.compression == DoubaoCompression.gzip
            ? Uint8List.fromList(gzip.decode(compressed))
            : compressed;
        if (header.messageType == DoubaoMessageType.clientFullRequest) {
          frames.add(<String, Object?>{
            'kind': 'full',
            'seq': seq,
            'json': jsonDecode(utf8.decode(raw)),
          });
          return;
        }
        final audioCount = frames
            .where((frame) => frame['kind'] == 'audio')
            .length;
        frames.add(<String, Object?>{
          'kind': 'audio',
          'seq': seq,
          'flags': header.flags,
          'len': raw.length,
        });
        if (header.flags & DoubaoFlags.negSequence != 0) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
              sequence: 99,
              payload: const <String, Object?>{
                'result': <String, Object?>{'text': '实时文本'},
              },
            ),
          );
        } else if (audioCount == 0) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence,
              sequence: 1,
              payload: const <String, Object?>{
                'result': <String, Object?>{'text': '实时'},
              },
            ),
          );
        }
      });
    });
    addTearDown(ws.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_doubao',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'http://127.0.0.1:${ws.port}',
        timeoutMs: 4000,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-live',
        accessToken: 'token-live',
      ),
    );

    h.service.startTake(77, fileId: 9);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    await waitUntil(
      () => frames.any((frame) => frame['kind'] == 'full'),
      reason: 'doubao initial full request',
    );
    final connection = ws.connections.single;
    expect(connection.headers['x-api-app-key'], <String>['app-live']);
    expect(connection.headers['x-api-access-key'], <String>['token-live']);
    expect(
      connection.headers['x-api-resource-id'],
      <String>['volc.seedasr.sauc.duration'],
    );
    expect(connection.headers.containsKey('x-api-key'), isFalse);
    expect(connection.headers.containsKey('authorization'), isFalse);

    await h.tap.write(pcm16(300));
    await waitUntil(
      () => h.partials.any((event) => event.text == '实时'),
      reason: 'doubao partial',
    );
    await waitUntil(
      () => frames.any(
        (frame) => frame['kind'] == 'audio' && frame['len'] == 6400,
      ),
      reason: 'doubao full 6400-byte audio frame',
    );

    final finalFuture = h.nextFinal();
    h.service.stopTake(77);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 77);
    expect(finalEvent.fileId, 9);
    expect(finalEvent.text, '实时文本');

    await waitUntil(
      () => frames.any(
        (frame) =>
            frame['kind'] == 'audio' &&
            ((frame['flags'] as int) & DoubaoFlags.negSequence) != 0,
      ),
      reason: 'doubao negative-sequence last frame',
    );
    final audioFrames = frames
        .where((frame) => frame['kind'] == 'audio')
        .toList(growable: false);
    expect(
      audioFrames.fold<int>(0, (sum, frame) => sum + (frame['len'] as int)),
      9600,
      reason: '300 ms @ 48 kHz downsamples to 9600 bytes @ 16 kHz',
    );
    final last = audioFrames.last;
    expect(last['flags'], DoubaoFlags.negWithSequence);
    expect((last['seq'] as int) < 0, isTrue);
    final full = frames.firstWhere((frame) => frame['kind'] == 'full');
    final payload = full['json']! as Map;
    expect((payload['audio'] as Map)['rate'], 16000);
    expect((payload['audio'] as Map)['format'], 'pcm');
    expect(full['seq'], 1);
    expect(h.errors, isEmpty);
  });

  test('xfyunIat live take signs the URL, streams 40 ms frames, emits partial/final', () async {
    final received = <Map<String, dynamic>>[];
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        received.add(map);
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] == 0) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-live',
            'data': <String, Object?>{
              'status': 1,
              'result': <String, Object?>{
                'sn': 1,
                'pgs': 'apd',
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': '听写'},
                    ],
                  },
                ],
              },
            },
          });
        } else if (dataMap is Map && dataMap['status'] == 2) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-live',
            'data': <String, Object?>{
              'status': 2,
              'result': <String, Object?>{
                'sn': 1,
                'ls': true,
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': '听写文本'},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });
    addTearDown(ws.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_iat',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 4000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-live',
        apiKey: 'key-live',
        apiSecret: 'secret-live',
      ),
    );

    h.service.startTake(78, fileId: 10);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    final connection = ws.connections.single;
    expect(connection.uri.path, '/v2/iat');
    expect(
      connection.uri.queryParameters['host'],
      '127.0.0.1:${ws.port}',
    );
    expect(connection.uri.queryParameters['date'], isNotEmpty);
    final auth = connection.uri.queryParameters['authorization'];
    expect(auth, isNotNull);
    expect(auth, isNotEmpty);
    final decodedAuth = utf8.decode(base64.decode(auth!));
    expect(decodedAuth, contains('api_key="key-live"'));
    expect(decodedAuth, contains('algorithm="hmac-sha256"'));
    expect(connection.headers.containsKey('authorization'), isFalse);

    await h.tap.write(pcm16(300));
    await waitUntil(
      () => h.partials.any((event) => event.text == '听写'),
      reason: 'iat partial',
    );
    await waitUntil(
      () => received.length >= 7,
      reason: 'iat 40 ms frames reach the server',
    );
    final first = received.first;
    expect((first['common'] as Map)['app_id'], 'app-live');
    expect((first['business'] as Map)['language'], 'zh_cn');
    expect((first['business'] as Map)['dwa'], 'wpgs');
    expect((first['data'] as Map)['status'], 0);
    expect(
      base64.decode((first['data'] as Map)['audio'] as String).length,
      1280,
    );

    final finalFuture = h.nextFinal();
    h.service.stopTake(78);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 78);
    expect(finalEvent.fileId, 10);
    expect(finalEvent.text, '听写文本');

    await waitUntil(
      () => received.any((map) {
        final data = map['data'];
        return data is Map && data['status'] == 2;
      }),
      reason: 'iat last frame',
    );
    var audioBytes = 0;
    for (final map in received) {
      final data = map['data'];
      if (data is Map && data['audio'] is String) {
        audioBytes += base64.decode(data['audio'] as String).length;
      }
    }
    expect(audioBytes, 9600);
    expect(received.last['data'], <String, Object?>{'status': 2});
    expect(h.errors, isEmpty);
  });

  test('xfyunLfasr live take without apiKey uploads the accumulated audio on stop', () async {
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"order-live"}',
      resultJsonSequence: <String>[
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
                          <String, Object?>{'w': '批量文本'},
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

    final h = await _boot(
      profile: _profile(
        id: 'p_live_lfasr',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 4000,
        // `auto` would pick IAT for this short take; the live batch path must
        // force LFASR because this profile has no IAT key.
        options: const <String, Object?>{'fileMode': 'auto'},
      ),
      secret: const AsrSecretBundle(
        appId: 'app-lfasr',
        apiSecret: 'secret-lfasr',
      ),
    );

    h.service.startTake(88, fileId: 3);
    await h.tap.waitForClients(1);
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.ready,
      reason: 'lfasr batch session ready',
    );
    await h.tap.write(pcm16(300));
    await h.tap.drainAndWaitForReconnect();
    final finalFuture = h.nextFinal();
    h.service.stopTake(88);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 88);
    expect(finalEvent.fileId, 3);
    expect(finalEvent.text, '批量文本');

    expect(http.requests.map((request) => request.uri.path).toList(), [
      '/v2/api/upload',
      '/v2/api/getResult',
    ]);
    final upload = http.requests.first;
    expect(upload.method, 'POST');
    expect(upload.uri.queryParameters['duration'], '300');
    expect(upload.uri.queryParameters['audioMode'], 'fileStream');
    expect(upload.bodyBytes.length, 44 + 9600);
    expect(http.requests[1].uri.queryParameters['orderId'], 'order-live');
    expect(h.errors, isEmpty);
  });

  test('xfyunLfasr live take with apiKey maps to a signed IAT stream', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] == 2) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-map',
            'data': <String, Object?>{
              'status': 2,
              'result': <String, Object?>{
                'sn': 1,
                'ls': true,
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': '映射听写'},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"unused"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_lfasr_map',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 4000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-map',
        apiKey: 'key-map',
        apiSecret: 'secret-map',
      ),
    );

    h.service.startTake(89, fileId: 4);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    final connection = ws.connections.single;
    expect(connection.uri.path, '/v2/iat');
    final auth = connection.uri.queryParameters['authorization']!;
    expect(
      utf8.decode(base64.decode(auth)),
      contains('api_key="key-map"'),
    );

    await h.tap.write(pcm16(200));
    final finalFuture = h.nextFinal();
    h.service.stopTake(89);
    final finalEvent = await finalFuture;
    expect(finalEvent.text, '映射听写');
    expect(finalEvent.takeToken, 89);
    expect(finalEvent.fileId, 4);
    expect(http.requests, isEmpty, reason: 'apiKey present: live stream, not batch');
    expect(h.errors, isEmpty);
  });

  test('xfyunIat live reconnect keeps the confirmed partial prefix', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (connection.index == 0 && dataMap is Map && dataMap['status'] == 0) {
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
                      <String, Object?>{'w': '前半'},
                    ],
                  },
                ],
              },
            },
          });
          await connection.close();
        } else if (dataMap is Map && dataMap['status'] == 2) {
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
                      <String, Object?>{'w': '后半'},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });
    addTearDown(ws.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_iat_reconnect',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 3000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-reconnect',
        apiKey: 'key-reconnect',
        apiSecret: 'secret-reconnect',
      ),
    );

    h.service.startTake(91, fileId: 6);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(300));
    await waitUntil(
      () => h.partials.any((event) => event.text == '前半'),
      reason: 'first partial before disconnect',
    );
    await waitUntil(
      () => ws.connections.length == 2,
      timeout: const Duration(seconds: 5),
      reason: 'reconnected provider session',
    );
    final finalFuture = h.nextFinal();
    h.service.stopTake(91);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 91);
    expect(finalEvent.fileId, 6);
    expect(finalEvent.text, '前半后半');
    expect(h.errors, isEmpty);
  });

  test('doubaoStream live auth error marks health failed without reconnect', () async {
    final ws = await FakeCloudWsServer.start(
      null,
      rejectStatus: 401,
    );
    addTearDown(ws.close);
    final h = await _boot(
      profile: _profile(
        id: 'p_live_doubao_auth',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: ws.wsBase,
        timeoutMs: 2000,
        options: const <String, Object?>{'authMode': 'apiKey'},
      ),
      secret: const AsrSecretBundle(apiKey: 'bad-key'),
    );

    final errorFuture = h.service.events
        .firstWhere((event) => event.isError)
        .timeout(const Duration(seconds: 4));
    h.service.startTake(90, fileId: 5);
    final error = await errorFuture;
    expect(error.takeToken, 90);
    expect(error.code, 'auth_failed');
    await waitUntil(
      () => h.service.health.value == AsrServiceHealth.failed,
      reason: 'auth failure health',
    );
    expect(ws.connections, isEmpty);
    expect(h.finals, isEmpty);
  });
}
