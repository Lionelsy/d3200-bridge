// Provider segmentation parity for local file transcription.
//
// These cases pin the per-provider request shapes, segment cuts, frame
// counts and stored transcripts of the cloud adapters that consume a decoded
// local recording. They must stay green before and after the bounded-decode
// change; only the deliberate LFASR `fileMode=iat` segmentation over 55 s
// starts red (the adapter normalizes that mode onto the segmented IAT path).
//
// Every fixture is written incrementally to a temporary WAV file (44-byte
// header plus repeated PCM in writes of at most 64 KiB) and only synthetic
// silence is used. Assertions are on counts, order and bytes; timings are
// printed, never asserted.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_protocol.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_iat_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_cloud_fakes.dart';
import '../support/asr_fakes.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _tempDir;

final _zh = lookupAppLocalizations(const Locale('zh'));

/// ASCII segment text that joins without a separator at [joinAsrText]:
/// the trailing `]` is not alphanumeric.
String _segText(int index) => 'seg[$index]';

Uint8List _wav16kHeader(int dataLength) {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  return header.buffer.asUint8List();
}

/// Writes a synthetic 16 kHz mono PCM16 WAV incrementally.
Future<String> _writeSyntheticWav16k(int fileId, int seconds) async {
  final dataLength = 16000 * 2 * seconds;
  final path = p.join(_exports.path, '$fileId.wav');
  final raf = await File(path).open(mode: FileMode.write);
  try {
    await raf.writeFrom(_wav16kHeader(dataLength));
    final block = Uint8List(64000);
    var remaining = dataLength;
    while (remaining > 0) {
      final n = remaining < block.length ? remaining : block.length;
      await raf.writeFrom(block, 0, n);
      remaining -= n;
    }
  } finally {
    await raf.close();
  }
  return path;
}

Future<void> _resetLocalState() async {
  final type = FileSystemEntity.typeSync(_root.transcriptsFile.path);
  if (type == FileSystemEntityType.directory) {
    Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(_root.transcriptsFile.path).deleteSync();
  }
  final temporary = File('${_root.transcriptsFile.path}.tmp');
  if (temporary.existsSync()) temporary.deleteSync();
  if (_exports.existsSync()) _exports.deleteSync(recursive: true);
  _exports.createSync(recursive: true);
}

AsrProfile _profile({
  required String id,
  required String provider,
  String baseUrl = '',
  String model = '',
  int timeoutMs = 10000,
  int chunkSeconds = 6,
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: provider,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  timeoutMs: timeoutMs,
  chunkSeconds: chunkSeconds,
  options: options,
  secretRef: 'memory:$id',
);

Future<AsrService> _serviceFor({
  required AsrProfile profile,
  required AsrSecretBundle secret,
  AsrHttpClient? httpClient,
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
}) async {
  final store = AsrProfileStore(
    fileResolver: () async =>
        File(p.join(_tempDir.path, 'profiles_${profile.id}.json')),
    legacyFileResolver: () async =>
        File(p.join(_tempDir.path, 'legacy_${profile.id}.json')),
  );
  final memory = MemoryAsrSecretBundleStore();
  await memory.write(secret);
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: httpClient,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: memory,
    pcmPort: 0,
    retryPolicy: retryPolicy,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return service;
}

RecorderController _controller(AsrService asr) {
  final controller = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(controller.dispose);
  return controller;
}

// --- Fake servers -----------------------------------------------------------

Uint8List _doubaoServerFrame({
  required Map<String, Object?> payload,
  int messageType = DoubaoMessageType.serverFullResponse,
  int flags = DoubaoFlags.posSequence,
  int? sequence,
}) {
  final encoded = utf8.encode(jsonEncode(payload));
  final body = gzip.encode(encoded);
  final builder = BytesBuilder(copy: false)
    ..add(<int>[
      0x11,
      ((messageType & 0xf) << 4) | (flags & 0xf),
      (0x1 << 4) | 1,
      0x00,
    ]);
  if (flags & DoubaoFlags.posSequence != 0) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setInt32(0, sequence ?? 1, Endian.big);
    builder.add(bytes);
  }
  final size = Uint8List(4);
  ByteData.sublistView(size).setUint32(0, body.length, Endian.big);
  builder
    ..add(size)
    ..add(body);
  return builder.takeBytes();
}

class _DoubaoClientFrame {
  _DoubaoClientFrame({
    required this.messageType,
    required this.flags,
    required this.isLast,
    required this.audio,
  });

  final int messageType;
  final int flags;
  final bool isLast;
  final Uint8List audio;
}

/// Decodes the client-to-server Doubao binary frames recorded by the fake
/// WebSocket server. The full-request frame carries JSON, audio frames carry
/// optional gzip-compressed raw PCM.
List<_DoubaoClientFrame> _doubaoClientFrames(FakeCloudWsConnection c) {
  final frames = <_DoubaoClientFrame>[];
  for (final raw in c.messages) {
    if (raw is! List<int>) continue;
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    if (bytes.length < 4) continue;
    final header = DoubaoHeader.parse(bytes);
    if (header.messageType == DoubaoMessageType.clientFullRequest) continue;
    var offset = header.headerSize * 4;
    if (header.flags & DoubaoFlags.posSequence != 0) offset += 4;
    if (header.flags & DoubaoFlags.msgWithEvent != 0) offset += 4;
    final view = ByteData.sublistView(bytes);
    final length = view.getUint32(offset, Endian.big);
    offset += 4;
    final body = Uint8List.sublistView(bytes, offset, offset + length);
    final audio = header.compression == DoubaoCompression.gzip
        ? Uint8List.fromList(gzip.decode(body))
        : Uint8List.fromList(body);
    frames.add(
      _DoubaoClientFrame(
        messageType: header.messageType,
        flags: header.flags,
        isLast: header.flags & DoubaoFlags.negSequence != 0,
        audio: audio,
      ),
    );
  }
  return frames;
}

class _IatFrameSummary {
  _IatFrameSummary({
    required this.audioFrames,
    required this.audioBytes,
    required this.allFramesAligned,
    required this.nonZeroBytes,
    required this.firstIsFirstFrame,
    required this.lastFrameStatusIsTwo,
    required this.messages,
  });

  final int audioFrames;
  final int audioBytes;
  final bool allFramesAligned;
  final int nonZeroBytes;
  final bool firstIsFirstFrame;
  final bool lastFrameStatusIsTwo;
  final List<String> messages;
}

List<String> _iatTextMessages(FakeCloudWsConnection c) =>
    c.messages.whereType<String>().toList(growable: false);

_IatFrameSummary _summarizeIatConnection(FakeCloudWsConnection c) {
  final textMessages = _iatTextMessages(c);
  final decoded = <Map<String, dynamic>>[];
  for (final raw in textMessages) {
    final parsed = jsonDecode(raw);
    if (parsed is Map<String, dynamic>) decoded.add(parsed);
  }
  var audioFrames = 0;
  var audioBytes = 0;
  var aligned = true;
  var nonZero = 0;
  var firstIsFirstFrame = false;
  if (decoded.isNotEmpty) {
    final first = decoded.first;
    final data = first['data'];
    firstIsFirstFrame =
        first['common'] is Map &&
        first['business'] is Map &&
        data is Map &&
        data['status'] == 0 &&
        data['audio'] is String;
  }
  for (final message in decoded) {
    final data = message['data'];
    if (data is! Map) continue;
    if (data['status'] != 0 && data['status'] != 1) continue;
    final audio = data['audio'];
    if (audio is! String) continue;
    final bytes = base64.decode(audio);
    audioFrames++;
    audioBytes += bytes.length;
    if (bytes.length != 1280) aligned = false;
    for (final byte in bytes) {
      if (byte != 0) nonZero++;
    }
  }
  var lastStatusTwo = false;
  if (decoded.isNotEmpty) {
    final last = decoded.last;
    final data = last['data'];
    lastStatusTwo = data is Map && data['status'] == 2 && data['audio'] == null;
  }
  return _IatFrameSummary(
    audioFrames: audioFrames,
    audioBytes: audioBytes,
    allFramesAligned: aligned,
    nonZeroBytes: nonZero,
    firstIsFirstFrame: firstIsFirstFrame,
    lastFrameStatusIsTwo: lastStatusTwo,
    messages: textMessages,
  );
}

/// Starts a fake IAT WebSocket server that answers each final frame
/// (`data.status == 2`) with `seg[<connection index>]`.
Future<FakeCloudWsServer> _startIatServer() => FakeCloudWsServer.start((
  connection,
) {
  connection.incoming.listen((data) async {
    if (data is! String) return;
    final map = jsonDecode(data);
    if (map is! Map) return;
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
                  <String, Object?>{'w': _segText(connection.index)},
                ],
              },
            ],
          },
        },
      });
    }
  });
});

class _LfasrRequest {
  _LfasrRequest({
    required this.method,
    required this.uri,
    required this.contentType,
    required this.declaredContentLength,
    required this.transferEncoding,
    required this.bodyBytes,
  });

  final String method;
  final Uri uri;
  final String? contentType;
  final String? declaredContentLength;
  final String? transferEncoding;
  final Uint8List bodyBytes;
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
        _LfasrRequest(
          method: request.method,
          uri: request.uri,
          contentType: request.headers.contentType?.mimeType,
          declaredContentLength: request.headers.value('content-length'),
          transferEncoding: request.headers.value('transfer-encoding'),
          bodyBytes: Uint8List.fromList(body),
        ),
      );
      try {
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
      } catch (_) {
        // The client may have aborted while the response was being written.
      }
    });
    return fake;
  }

  final HttpServer _server;
  final List<_LfasrRequest> requests = <_LfasrRequest>[];
  int get port => _server.port;
  Future<void> close() => _server.close(force: true);
}

String _completedLfasrResult(String text) => jsonEncode(<String, Object?>{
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
                  <String, Object?>{'w': text},
                ],
              },
            ],
          },
        ],
      },
    },
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_provider_bounded_');
    final settingsDir = await Directory.systemTemp.createTemp(
      'anker_provider_bounded_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
    addTearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      try {
        await settingsDir.delete(recursive: true);
      } catch (_) {}
      await removeAppTestRoot(_root);
    });
  });

  setUp(() async {
    _exports = _root.exportsDir;
    await _resetLocalState();
    _tempDir = await Directory.systemTemp.createTemp(
      'anker_provider_bounded_store_',
    );
    AsrSecretSaveJournal.debugFileOverride = File(
      p.join(_tempDir.path, 'asr_secret_save.json'),
    );
  });

  tearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
    try {
      if (await _tempDir.exists()) await _tempDir.delete(recursive: true);
    } catch (_) {}
  });

  test('doubaoStream 601 s splits into two sessions with 3000 and 5 frames', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! List<int>) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        if (bytes.length < 4) return;
        final header = DoubaoHeader.parse(bytes);
        if (header.messageType == DoubaoMessageType.clientFullRequest) {
          return;
        }
        if ((header.flags & DoubaoFlags.negSequence) != 0) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
              sequence: 99,
              payload: <String, Object?>{
                'result': <String, Object?>{'text': _segText(connection.index)},
              },
            ),
          );
        }
      });
    });
    addTearDown(ws.close);

    final stopwatch = Stopwatch()..start();
    const fileId = 3101;
    final path = await _writeSyntheticWav16k(fileId, 601);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_doubao',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: ws.wsBase,
        timeoutMs: 20000,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
      ),
      secret: const AsrSecretBundle(appId: 'app-doubao', accessToken: 'tok-doubao'),
    );
    final c = _controller(asr);
    final fractions = <double>[];
    void onProgress() {
      final job = c.localTranscription.value;
      if (job != null) fractions.add(job.fraction);
    }

    c.localTranscription.addListener(onProgress);
    addTearDown(() => c.localTranscription.removeListener(onProgress));
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '${_segText(0)}${_segText(1)}');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(c.transcriptForPath(path), '${_segText(0)}${_segText(1)}');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '${_segText(0)}${_segText(1)}');
    expect(stored.byFileId[fileId], '${_segText(0)}${_segText(1)}');
    expect(ws.connections, hasLength(2), reason: '601 s -> 600 s + 1 s');
    final first = _doubaoClientFrames(ws.connections[0]);
    final second = _doubaoClientFrames(ws.connections[1]);
    expect(first.where((frame) => !frame.isLast), hasLength(3000));
    expect(second.where((frame) => !frame.isLast), hasLength(5));
    expect(first.where((frame) => frame.isLast), hasLength(1));
    expect(second.where((frame) => frame.isLast), hasLength(1));
    var audioBytes = 0;
    var nonZero = 0;
    for (final frame in <_DoubaoClientFrame>[...first, ...second]) {
      if (!frame.isLast) {
        expect(frame.audio.length, 6400);
      }
      audioBytes += frame.audio.length;
      for (final byte in frame.audio) {
        if (byte != 0) nonZero++;
      }
    }
    expect(audioBytes, 601 * 32000);
    expect(nonZero, 0);
    expect(fractions.any((fraction) => fraction == 1.0), isTrue);
    expect(c.localTranscription.value, isNull);
    stopwatch.stop();
    print(
      'PARITY case=doubao-601s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=3000+5',
    );
  });

  test('xfyunIat 56 s splits into two signed sessions', () async {
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3111;
    final path = await _writeSyntheticWav16k(fileId, 56);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_iat56',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 15000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-iat',
        apiKey: 'key-iat',
        apiSecret: 'secret-iat',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '${_segText(0)}${_segText(1)}');
    expect(ws.connections, hasLength(2), reason: '56 s -> 55 s + 1 s');
    for (final connection in ws.connections) {
      expect(connection.uri.path, '/v2/iat');
      expect(connection.uri.queryParameters['authorization'], isNotEmpty);
    }
    final first = _summarizeIatConnection(ws.connections[0]);
    final second = _summarizeIatConnection(ws.connections[1]);
    expect(first.audioFrames, 1375);
    expect(second.audioFrames, 25);
    expect(first.audioBytes, 55 * 32000);
    expect(second.audioBytes, 1 * 32000);
    for (final summary in <_IatFrameSummary>[first, second]) {
      expect(summary.allFramesAligned, isTrue);
      expect(summary.nonZeroBytes, 0);
      expect(summary.firstIsFirstFrame, isTrue);
      expect(summary.lastFrameStatusIsTwo, isTrue);
    }
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '${_segText(0)}${_segText(1)}');
    expect(stored.byFileId[fileId], '${_segText(0)}${_segText(1)}');
    stopwatch.stop();
    print(
      'PARITY case=iat-56s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=1375+25',
    );
  });

  test('xfyunIat 120 s splits into three sessions with at most 1375 frames each', () async {
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3112;
    final path = await _writeSyntheticWav16k(fileId, 120);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_iat120',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 20000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-iat',
        apiKey: 'key-iat',
        apiSecret: 'secret-iat',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(
      outcome.text,
      '${_segText(0)}${_segText(1)}${_segText(2)}',
    );
    expect(ws.connections, hasLength(3), reason: '120 s -> 55 + 55 + 10 s');
    final summaries = ws.connections
        .map(_summarizeIatConnection)
        .toList(growable: false);
    final counts = summaries.map((summary) => summary.audioFrames).toList();
    expect(counts, <int>[1375, 1375, 250]);
    for (final count in counts) {
      expect(count, lessThanOrEqualTo(1375));
    }
    expect(
      summaries.map((summary) => summary.audioBytes).reduce((a, b) => a + b),
      120 * 32000,
    );
    for (final summary in summaries) {
      expect(summary.allFramesAligned, isTrue);
      expect(summary.nonZeroBytes, 0);
      expect(summary.firstIsFirstFrame, isTrue);
      expect(summary.lastFrameStatusIsTwo, isTrue);
    }
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '${_segText(0)}${_segText(1)}${_segText(2)}');
    stopwatch.stop();
    print(
      'PARITY case=iat-120s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=${counts.join("+")}',
    );
  });

  test('xfyunLfasr auto 60 s uploads one exact WAV and polls once', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((_) {});
    });
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"order-parity"}',
      resultJsonSequence: <String>[_completedLfasrResult('long-upload')],
    );
    addTearDown(http.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3113;
    final path = await _writeSyntheticWav16k(fileId, 60);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_lfasr60',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 5000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-lfasr',
        apiKey: 'key-lfasr',
        apiSecret: 'secret-lfasr',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'long-upload');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(ws.connections, isEmpty);
    expect(
      http.requests.map((request) => request.uri.path).toList(),
      <String>['/v2/api/upload', '/v2/api/getResult'],
    );
    final upload = http.requests.first;
    expect(upload.method, 'POST');
    expect(upload.contentType, 'application/octet-stream');
    expect(upload.transferEncoding, isNull);
    expect(upload.uri.queryParameters['duration'], '60000');
    expect(upload.uri.queryParameters['audioMode'], 'fileStream');
    expect(upload.uri.queryParameters['fileSize'], '${44 + 16000 * 2 * 60}');
    expect(upload.bodyBytes.length, 44 + 16000 * 2 * 60);
    expect(
      int.tryParse(upload.declaredContentLength ?? ''),
      upload.bodyBytes.length,
    );
    final expectedBody = buildWav16k(Uint8List(16000 * 2 * 60));
    expect(upload.bodyBytes, expectedBody);
    expect(http.requests[1].uri.queryParameters['orderId'], 'order-parity');
    expect(http.requests[1].bodyBytes, isEmpty);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'long-upload');
    expect(stored.byFileId[fileId], 'long-upload');
    stopwatch.stop();
    print(
      'PARITY case=lfasr-60s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'requests=${http.requests.length} uploadBytes=${upload.bodyBytes.length}',
    );
  });

  test('xfyunLfasr auto fallback for 10105 and 11200 uploads once and runs two IAT sessions with notice', () async {
    for (final code in <String>['10105', '11200']) {
      final ws = await _startIatServer();
      addTearDown(ws.close);
      final http = await _FakeLfasrHttp.start(
        uploadJson: '{"code":"$code","message":"not enabled"}',
        resultJsonSequence: const <String>[],
      );
      addTearDown(http.close);
      final stopwatch = Stopwatch()..start();

      final suffix = code == '10105' ? 'a' : 'b';
      final fileId = code == '10105' ? 3114 : 3115;
      final path = await _writeSyntheticWav16k(fileId, 60);
      final asr = await _serviceFor(
        profile: _profile(
          id: 'p_parity_fallback_$suffix',
          provider: AsrProviderIds.xfyunLfasr,
          baseUrl: 'http://127.0.0.1:${http.port}',
          timeoutMs: 10000,
          options: <String, Object?>{
            'fileMode': 'auto',
            'iatBaseUrl': '${ws.wsBase}/v2/iat',
          },
        ),
        secret: const AsrSecretBundle(
          appId: 'app-fallback',
          apiKey: 'key-fallback',
          apiSecret: 'secret-fallback',
        ),
      );
      final c = _controller(asr);
      await c.loadAsrSettings();

      final outcome = await c.transcribeLocalExport(path);

      expect(outcome.status, LocalTranscriptionStatus.done, reason: code);
      expect(
        outcome.text,
        '${_segText(0)}${_segText(1)}',
        reason: code,
      );
      expect(outcome.noticeKey, 'settingsAsrFallbackIatNotice', reason: code);
      expect(
        outcome.notice,
        _zh.settingsAsrFallbackIatNotice,
        reason: code,
      );
      expect(
        http.requests.map((request) => request.uri.path).toList(),
        <String>['/v2/api/upload'],
        reason: code,
      );
      expect(ws.connections, hasLength(2), reason: '$code: 60 s -> 55 s + 5 s');
      final summaries = ws.connections
          .map(_summarizeIatConnection)
          .toList(growable: false);
      expect(
        summaries.map((summary) => summary.audioFrames).toList(),
        <int>[1375, 125],
        reason: code,
      );
      for (final summary in summaries) {
        expect(summary.nonZeroBytes, 0, reason: code);
        expect(summary.firstIsFirstFrame, isTrue, reason: code);
        expect(summary.lastFrameStatusIsTwo, isTrue, reason: code);
      }
      final stored = await TranscriptStore.load();
      expect(stored.byPath[path], '${_segText(0)}${_segText(1)}', reason: code);
      expect(
        stored.byFileId[fileId],
        '${_segText(0)}${_segText(1)}',
        reason: code,
      );
      stopwatch.stop();
      print(
        'PARITY case=lfasr-fallback-$code elapsedMs=${stopwatch.elapsedMilliseconds} '
        'sessions=${ws.connections.length} frames=1375+125',
      );
    }
  });

  test('xfyunLfasr fileMode=iat routes 40 s to one IAT session without uploading', () async {
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"must-not-upload"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3116;
    final path = await _writeSyntheticWav16k(fileId, 40);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_iat40',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 10000,
        options: <String, Object?>{
          'fileMode': 'iat',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-iat40',
        apiKey: 'key-iat40',
        apiSecret: 'secret-iat40',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, _segText(0));
    expect(http.requests, isEmpty);
    expect(ws.connections, hasLength(1));
    final summary = _summarizeIatConnection(ws.connections.single);
    expect(summary.audioFrames, 1000);
    expect(summary.audioBytes, 40 * 32000);
    expect(summary.lastFrameStatusIsTwo, isTrue);
    stopwatch.stop();
    print(
      'PARITY case=lfasr-iat-40s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=${summary.audioFrames}',
    );
  });

  test('xfyunLfasr fileMode=iat segments 60 s into two IAT sessions without uploading', () async {
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"must-not-upload"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3117;
    final path = await _writeSyntheticWav16k(fileId, 60);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_iat60',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 10000,
        options: <String, Object?>{
          'fileMode': 'iat',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-iat60',
        apiKey: 'key-iat60',
        apiSecret: 'secret-iat60',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(
      ws.connections,
      hasLength(2),
      reason: 'fileMode=iat over 55 s is segmented into 55 s + 5 s',
    );
    expect(outcome.text, '${_segText(0)}${_segText(1)}');
    expect(http.requests, isEmpty);
    final summaries = ws.connections
        .map(_summarizeIatConnection)
        .toList(growable: false);
    expect(
      summaries.map((summary) => summary.audioFrames).toList(),
      <int>[1375, 125],
    );
    for (final summary in summaries) {
      expect(summary.nonZeroBytes, 0);
      expect(summary.lastFrameStatusIsTwo, isTrue);
    }
    stopwatch.stop();
    print(
      'PARITY case=lfasr-iat-60s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=1375+125',
    );
  });

  test('xfyunLfasr fileMode=auto with key routes 40 s to one IAT session without uploading', () async {
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"must-not-upload"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3118;
    final path = await _writeSyntheticWav16k(fileId, 40);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_auto40',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 10000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-auto40',
        apiKey: 'key-auto40',
        apiSecret: 'secret-auto40',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, _segText(0));
    expect(http.requests, isEmpty);
    expect(ws.connections, hasLength(1));
    expect(
      _summarizeIatConnection(ws.connections.single).audioFrames,
      1000,
    );
    stopwatch.stop();
    print(
      'PARITY case=lfasr-auto-40s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'sessions=${ws.connections.length} frames=1000',
    );
  });

  test('xfyunLfasr fileMode=auto without apiKey stays on LFASR upload for a short file', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((_) {});
    });
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"order-nokey"}',
      resultJsonSequence: <String>[_completedLfasrResult('short-lfasr')],
    );
    addTearDown(http.close);
    final stopwatch = Stopwatch()..start();

    const fileId = 3119;
    final path = await _writeSyntheticWav16k(fileId, 5);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_autonokey',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 5000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      // No apiKey: fileMode=auto must not attempt the IAT path.
      secret: const AsrSecretBundle(
        appId: 'app-nokey',
        apiSecret: 'secret-nokey',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'short-lfasr');
    expect(ws.connections, isEmpty);
    expect(
      http.requests.map((request) => request.uri.path).toList(),
      <String>['/v2/api/upload', '/v2/api/getResult'],
    );
    final upload = http.requests.first;
    expect(upload.uri.queryParameters['duration'], '5000');
    expect(upload.bodyBytes.length, 44 + 16000 * 2 * 5);
    expect(
      int.tryParse(upload.declaredContentLength ?? ''),
      upload.bodyBytes.length,
    );
    stopwatch.stop();
    print(
      'PARITY case=lfasr-auto-nokey-5s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'requests=${http.requests.length}',
    );
  });

  test('openAi-compatible 7 s transcription chunks 6 + 6 + 1 s and retries 429', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    server.transcriptionStatusFor = (upload) =>
        upload.index == 0 ? 429 : 200;
    server.transcriptionRetryAfter = '0';
    server.transcriptionText = (upload) => 'chunk[${upload.index}]';
    final stopwatch = Stopwatch()..start();

    const fileId = 3120;
    final path = await _writeSyntheticWav16k(fileId, 7);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_openai',
        provider: AsrProviderIds.openAi,
        baseUrl: server.baseUrl,
        model: 'model-parity',
        options: const <String, Object?>{'fieldProfile': 'minimal'},
      ),
      secret: const AsrSecretBundle(apiKey: 'sk-parity-key'),
      retryPolicy: const AsrRetryPolicy(
        baseDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 5),
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'chunk[1]chunk[2]');
    expect(server.openAiBatches, hasLength(3));
    for (final upload in server.openAiBatches) {
      expect(upload.fields.keys.toSet(), <String>{'model'});
      expect(upload.fields['model'], 'model-parity');
      expect(upload.authorization, 'Bearer sk-parity-key');
    }
    expect(server.openAiBatches[0].wavBytes.length, 44 + 6 * 32000);
    expect(server.openAiBatches[1].wavBytes.length, 44 + 6 * 32000);
    expect(server.openAiBatches[2].wavBytes.length, 44 + 1 * 32000);
    stopwatch.stop();
    print(
      'PARITY case=openai-7s elapsedMs=${stopwatch.elapsedMilliseconds} '
      'batches=${server.openAiBatches.length}',
    );
  });

  test('local transcription cancel during a bounded run maps to cancelled and persists nothing', () async {
    final server = await FakeAsrServer.start();
    final gate = Completer<void>();
    addTearDown(() async {
      gate.complete();
      await server.close();
    });
    server.transcriptionGate = (_) => gate.future;
    server.transcriptionText = (_) => 'must-not-arrive';
    final stopwatch = Stopwatch()..start();

    const fileId = 3121;
    final path = await _writeSyntheticWav16k(fileId, 12);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_parity_cancel',
        provider: AsrProviderIds.openAi,
        baseUrl: server.baseUrl,
        model: 'model-cancel',
      ),
      secret: const AsrSecretBundle(apiKey: 'sk-cancel-key'),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final future = c.transcribeLocalExport(path);
    await waitUntil(
      () => c.localTranscription.value != null,
      reason: 'local transcription started',
    );
    await waitUntil(
      () => server.openAiTranscriptionRequests >= 1,
      reason: 'upload in flight',
    );
    c.cancelLocalTranscription();
    final outcome = await future.timeout(const Duration(seconds: 5));

    expect(outcome.status, LocalTranscriptionStatus.cancelled);
    expect(outcome.text, isEmpty);
    expect(c.localTranscription.value, isNull);
    expect(c.transcriptForPath(path), isNull);
    expect(c.transcriptSegmentsByPath[path], isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath.containsKey(path), isFalse);
    expect(stored.byFileId.containsKey(fileId), isFalse);
    expect(server.openAiTranscriptionRequests, 1);
    stopwatch.stop();
    print(
      'PARITY case=cancel-openai elapsedMs=${stopwatch.elapsedMilliseconds} '
      'requests=${server.openAiTranscriptionRequests}',
    );
  });

  test('IAT frame stream is byte-identical for one sendPcm16 call and sliced calls', () async {
    const seconds = 55;
    final pcm = Uint8List(seconds * 32000);
    final ws = await _startIatServer();
    addTearDown(ws.close);
    final profile = _profile(
      id: 'p_parity_frames',
      provider: AsrProviderIds.xfyunIat,
      baseUrl: '${ws.wsBase}/v2/iat',
      timeoutMs: 15000,
    );
    const secret = AsrSecretBundle(
      appId: 'app-frames',
      apiKey: 'key-frames',
      apiSecret: 'secret-frames',
    );

    Future<String> runSession(
      void Function(AsrStreamSession session) feed,
    ) async {
      final completer = Completer<String>();
      final session = const AsrXfyunIatAdapter(
        rotationPolicy: XfyunIatRotationPolicy.fileTranscription,
      ).openStream(
        profile,
        secret,
        AsrStreamOutput(
          onFinal: (text) {
            if (!completer.isCompleted) completer.complete(text);
          },
          onError: (error) {
            if (!completer.isCompleted) {
              completer.completeError(StateError('stream error ${error.kind}'));
            }
          },
        ),
      );
      final sub = session.events.listen((event) {
        if (event.type == AsrStreamEventType.finalText &&
            !completer.isCompleted) {
          completer.complete(event.text ?? '');
        } else if (event.type == AsrStreamEventType.error &&
            !completer.isCompleted) {
          completer.completeError(StateError('stream error'));
        }
      });
      try {
        feed(session);
        await session.close();
        return await completer.future.timeout(const Duration(seconds: 10));
      } finally {
        await sub.cancel();
      }
    }

    final singleWatch = Stopwatch()..start();
    final singleText = await runSession((session) {
      session.sendPcm16(pcm);
    });
    singleWatch.stop();
    expect(singleText, _segText(0));

    final slicedWatch = Stopwatch()..start();
    final slicedText = await runSession((session) {
      const pattern = <int>[1, 7, 1279, 1280, 1281, 3333, 32000, 12345];
      var offset = 0;
      var index = 0;
      while (offset < pcm.length) {
        final want = pattern[index++ % pattern.length];
        final end = math.min(offset + want, pcm.length);
        session.sendPcm16(Uint8List.sublistView(pcm, offset, end));
        offset = end;
      }
    });
    slicedWatch.stop();
    expect(slicedText, _segText(1));

    expect(ws.connections, hasLength(2));
    final single = _summarizeIatConnection(ws.connections[0]);
    final sliced = _summarizeIatConnection(ws.connections[1]);

    expect(single.audioFrames, 1375);
    expect(sliced.audioFrames, 1375);
    expect(single.audioBytes, 55 * 32000);
    expect(sliced.audioBytes, 55 * 32000);
    expect(single.allFramesAligned, isTrue);
    expect(sliced.allFramesAligned, isTrue);
    expect(single.nonZeroBytes, 0);
    expect(sliced.nonZeroBytes, 0);
    expect(single.firstIsFirstFrame, isTrue);
    expect(sliced.firstIsFirstFrame, isTrue);
    expect(single.lastFrameStatusIsTwo, isTrue);
    expect(sliced.lastFrameStatusIsTwo, isTrue);

    // The exact sequence of client JSON messages must match frame-for-frame.
    expect(sliced.messages, hasLength(single.messages.length));
    for (var i = 0; i < single.messages.length; i++) {
      expect(sliced.messages[i], single.messages[i], reason: 'message $i');
    }
    final firstFrame = jsonDecode(single.messages.first) as Map<String, dynamic>;
    final firstData = firstFrame['data'] as Map<String, dynamic>;
    expect(firstData['status'], 0);
    expect(single.messages[1], contains('"status":1'));
    final lastFrame = jsonDecode(single.messages.last) as Map<String, dynamic>;
    expect((lastFrame['data'] as Map<String, dynamic>)['status'], 2);

    print(
      'PARITY case=iat-frame-parity frames=${single.audioFrames} '
      'singleSendMs=${singleWatch.elapsedMilliseconds} '
      'slicedSendMs=${slicedWatch.elapsedMilliseconds}',
    );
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
