// Live take integration for cloud provider profiles.
//
// Exercises AsrService.startTake/stopTake with active doubaoStream, xfyunIat
// and xfyunLfasr profiles against loopback fakes (FakePcmTap + FakeCloudWsServer
// / fake LFASR HTTP). Covers 48k→16k forwarding, provider headers/URL signing,
// partial/final events, LFASR batch-on-stop, and the LFASR+IAT-key stream map.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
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
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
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
    var sentCorrection = false;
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
        } else if (dataMap is Map &&
            dataMap['status'] == 1 &&
            !sentCorrection) {
          sentCorrection = true;
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-live',
            'data': <String, Object?>{
              'status': 1,
              'result': <String, Object?>{
                'sn': 2,
                'pgs': 'apd',
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': '错误'},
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
                'sn': 3,
                'pgs': 'rpl',
                'rg': <int>[1, 2],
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
      () => h.partials.any((event) => event.text == '听写错误'),
      reason: 'iat append partial before dynamic correction',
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
    var receivedAudio = false;
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] != 2) {
          receivedAudio = true;
        }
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
    await waitUntil(
      () => receivedAudio,
      reason: 'IAT mapped stream forwarded audio before stop',
    );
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
    final receivedAudioOn = <int>{};
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] != 2) {
          receivedAudioOn.add(connection.index);
        }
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
    await h.tap.write(pcm16(100));
    await waitUntil(
      () => receivedAudioOn.contains(1),
      timeout: const Duration(seconds: 5),
      reason: 'post-reconnect audio reaches the new provider session',
    );
    final finalFuture = h.nextFinal();
    h.service.stopTake(91);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 91);
    expect(finalEvent.fileId, 6);
    expect(finalEvent.text, '前半后半');
    expect(h.errors, isEmpty);
  });

  test('xfyunIat pause closes the provider stream and resume reopens for the same take', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] == 0 && connection.index == 0) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-pause-0',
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
        } else if (dataMap is Map && dataMap['status'] == 2) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-pause-${connection.index}',
            'data': <String, Object?>{
              'status': 2,
              'result': <String, Object?>{
                'sn': 1,
                'ls': true,
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': connection.index == 0 ? '前半' : '后半'},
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
        id: 'p_live_iat_pause',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 4000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-pause',
        apiKey: 'key-pause',
        apiSecret: 'secret-pause',
      ),
    );

    h.service.startTake(81, fileId: 11);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(100));
    await waitUntil(
      () => h.partials.any((event) => event.text == '前半'),
      reason: 'partial before pause',
    );

    h.service.pauseTake(81);
    await ws.connections.single.waitClosed().timeout(
      const Duration(seconds: 4),
    );
    final framesBeforeResume = ws.connections.single.messages.length;
    await h.tap.write(pcm16(100));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      ws.connections.single.messages.length,
      framesBeforeResume,
      reason: 'paused provider stream must not receive new audio',
    );

    h.service.resumeTake(81);
    await ws.waitForConnections(2);
    await h.tap.write(pcm16(100));
    await waitUntil(
      () => ws.connections[1].messages.isNotEmpty,
      reason: 'resumed provider session receives audio',
    );
    final finalFuture = h.nextFinal();
    h.service.stopTake(81);
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 81);
    expect(finalEvent.text, '前半后半');
    expect(h.errors, isEmpty);
  });

  test('stop during provider handshake flushes buffered tail before closing', () async {
    final handshakeGate = Completer<void>();
    final handshakeStarted = Completer<void>();
    final ws = await FakeCloudWsServer.start(
      (connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          final dataMap = map['data'];
          if (dataMap is Map && dataMap['status'] == 2) {
            await connection.sendText(<String, Object?>{
              'code': 0,
              'sid': 's-stop-tail',
              'data': <String, Object?>{
                'status': 2,
                'result': <String, Object?>{
                  'sn': 1,
                  'ls': true,
                  'ws': <Object?>[
                    <String, Object?>{
                      'cw': <Object?>[
                        <String, Object?>{'w': '停止补发'},
                      ],
                    },
                  ],
                },
              },
            });
          }
        });
      },
      beforeUpgrade: (_) async {
        if (!handshakeStarted.isCompleted) handshakeStarted.complete();
        await handshakeGate.future;
      },
    );
    addTearDown(ws.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_stop_tail',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 4000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-stop-tail',
        apiKey: 'key-stop-tail',
        apiSecret: 'secret-stop-tail',
      ),
    );
    h.service.startTake(83, fileId: 13);
    await handshakeStarted.future.timeout(const Duration(seconds: 4));
    await h.tap.waitForClients(1);
    await h.tap.write(pcm16(160));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final finalFuture = h.nextFinal();
    h.service.stopTake(83);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    handshakeGate.complete();

    await waitUntil(
      () => ws.connections.isNotEmpty && ws.connections.single.messages.length >= 3,
      reason: 'handshake completes and stop flushes header/audio/final frames',
    );
    final messages = ws.connections.single.messages
        .whereType<String>()
        .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
        .toList();
    final statuses = messages
        .map((message) => (message['data'] as Map?)?['status'])
        .whereType<int>()
        .toList();
    expect(statuses, containsAllInOrder(<int>[0, 1, 2]));
    final finalEvent = await finalFuture;
    expect(finalEvent.takeToken, 83);
    expect(finalEvent.text, '停止补发');
    expect(h.errors, isEmpty);
  });

  test('late provider final/partial/error after stop are ignored', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! List<int> || data.length < 4) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        final header = DoubaoHeader.parse(bytes);
        if (header.messageType == DoubaoMessageType.clientFullRequest) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence,
              sequence: 2,
              payload: const <String, Object?>{
                'result': <String, Object?>{'text': '草稿'},
              },
            ),
          );
        } else if (header.flags & DoubaoFlags.negSequence != 0) {
          unawaited(
            Future<void>.delayed(const Duration(milliseconds: 300), () async {
              await connection.sendBytes(
                _doubaoServerFrame(
                  flags: DoubaoFlags.posSequence,
                  sequence: 3,
                  payload: const <String, Object?>{
                    'result': <String, Object?>{'text': '晚到'},
                  },
                ),
              );
              await connection.sendBytes(
                _doubaoServerFrame(
                  messageType: DoubaoMessageType.serverErrorResponse,
                  flags: 0,
                  errorCode: 45000081,
                  payload: const <String, Object?>{},
                ),
              );
              await connection.sendBytes(
                _doubaoServerFrame(
                  flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
                  sequence: 4,
                  payload: const <String, Object?>{
                    'result': <String, Object?>{'text': '晚到终稿'},
                  },
                ),
              );
            }),
          );
        }
      });
    });
    addTearDown(ws.close);

    final h = await _boot(
      profile: _profile(
        id: 'p_live_late',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: ws.wsBase,
        timeoutMs: 2000,
        options: const <String, Object?>{'authMode': 'apiKey'},
      ),
      secret: const AsrSecretBundle(apiKey: 'key-late'),
      finalTimeout: const Duration(milliseconds: 120),
    );
    h.service.startTake(82, fileId: 12);
    await ws.waitForConnections(1);
    await h.tap.waitForClients(1);
    await waitUntil(
      () => h.partials.any((event) => event.text == '草稿'),
      reason: 'initial partial before stop',
    );
    await h.tap.write(pcm16(100));
    final finalFuture = h.nextFinal();
    h.service.stopTake(82);
    final finalEvent = await finalFuture;
    expect(finalEvent.text, '草稿');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(h.finals, hasLength(1));
    expect(h.finals.single.text, '草稿');
    expect(h.partials.where((event) => event.text == '晚到'), isEmpty);
    expect(h.errors, isEmpty);
  });

  test('controller + real service: default-endpoint profile enables and startTake works after enabled switch', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((_) {});
    });
    addTearDown(ws.close);
    final dir = await Directory.systemTemp.createTemp('anker_switch_live_');
    AsrSecretSaveJournal.debugFileOverride = File(
      p.join(dir.path, 'asr_secret_save.json'),
    );
    addTearDown(() async {
      AsrSecretSaveJournal.debugFileOverride = null;
      await AsrProfileStore.debugDrainPendingWrites();
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });
    final store = AsrProfileStore(
      fileResolver: () async => File(p.join(dir.path, 'asr_profiles.json')),
      legacyFileResolver: () async =>
          File(p.join(dir.path, 'asr_settings.json')),
    );
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(
      const AsrSecretBundle(appId: 'app-switch', accessToken: 'token-switch'),
    );
    await store.save(
      AsrProfilesDocument(
        profiles: <AsrProfile>[
          _profile(
            id: 'p_switch1',
            provider: AsrProviderIds.doubaoStream,
            baseUrl: ws.wsBase,
            options: const <String, Object?>{'authMode': 'appKey'},
          ),
          _profile(
            id: 'p_switch2',
            provider: AsrProviderIds.doubaoStream,
            baseUrl: ws.wsBase,
            options: const <String, Object?>{'authMode': 'appKey'},
          ),
        ],
      ),
    );
    final tap = await FakePcmTap.start();
    addTearDown(tap.close);
    final service = AsrService.forTesting(
      settingsLoader: () async => const AsrSettings(),
      settingsSaver: (_) async {},
      secretStore: MemoryAsrSecretStore(),
      profileStore: store,
      profileTransaction: AsrProfileTransaction(profileStore: store),
      profileSecretStore: memory,
      pcmPort: tap.port,
      tailDrain: Duration.zero,
      finalTimeout: const Duration(seconds: 2),
      logSink: (_) {},
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    final controller = RecorderController(
      ble: _NoopBle(),
      loadPersistedState: false,
      asrService: service,
      persistedDeviceLoader: () async =>
          (bound: false, device: null, info: null),
      audioProfileSink: (_) async {},
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    );
    addTearDown(controller.dispose);
    await controller.loadAsrProfiles();
    expect(controller.activeAsrProfileId, isNull);

    expect(await controller.setActiveAsrProfile('p_switch1'), isTrue);
    expect(controller.activeAsrProfileId, 'p_switch1');
    expect(
      controller.asrConfigured,
      isTrue,
      reason: 'default-endpoint profile has empty baseUrl but is configured',
    );
    expect(controller.asrEnabled, isFalse);

    await controller.setAsrEnabled(true);
    expect(controller.asrEnabled, isTrue);
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'service ready after enabling default-endpoint profile',
    );
    service.startTake(90, fileId: 1);
    await ws.waitForConnections(1);
    await tap.waitForClients(1);

    expect(await controller.setActiveAsrProfile('p_switch2'), isTrue);
    expect(controller.activeAsrProfileId, 'p_switch2');
    expect(controller.asrEnabled, isTrue);
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'service ready after switching while enabled',
    );
    service.startTake(91, fileId: 2);
    await ws.waitForConnections(2);
    await waitUntil(
      () => tap.acceptedCount >= 2,
      reason: 'new take session after enabled profile switch',
    );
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


class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}
