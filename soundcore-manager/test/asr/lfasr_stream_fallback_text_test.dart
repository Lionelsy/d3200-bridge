// Streamed LFASR fallback text parity.
//
// AsrXfyunLfasrAdapter.transcribeFileStream documents that its 10105/11200
// IAT fallback mirrors transcribeFile. transcribeFile's segmented IAT
// fallback concatenates per-session text as returned, without inserting a
// separator between ASCII word boundaries; the streamed fallback must yield
// the same text for the same sessions. The bracket-boundary case is a
// negative control: text ending in a non-alphanumeric character already joins
// identically on both paths.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_lfasr_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_cloud_fakes.dart';

const AsrSecretBundle _secret = AsrSecretBundle(
  appId: 'app-lfasr-join',
  apiKey: 'key-lfasr-join',
  apiSecret: 'secret-lfasr-join',
);

Uint8List _wav16k(int dataLength) {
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
  return Uint8List(44 + dataLength)..setRange(0, 44, header.buffer.asUint8List());
}

AsrProfile _profile({required String wsBase, required int httpPort}) =>
    AsrProfile(
      id: 'p_lfasr_join',
      label: 'xfyunLfasr',
      provider: AsrProviderIds.xfyunLfasr,
      baseUrl: 'http://127.0.0.1:$httpPort',
      timeoutMs: 10000,
      options: <String, Object?>{
        'fileMode': 'auto',
        'iatBaseUrl': '$wsBase/v2/iat',
      },
      secretRef: 'memory:p_lfasr_join',
    );

/// Answers each final IAT frame (`data.status == 2`) with the text for the
/// connection's position: [`first`, `second`, `first`, `second`, ...].
Future<FakeCloudWsServer> _startIatServer(String first, String second) =>
    FakeCloudWsServer.start((connection) {
      final text = connection.index.isEven ? first : second;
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
                      <String, Object?>{'w': text},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });

class _FakeLfasrUpload {
  _FakeLfasrUpload._(this._server);

  static Future<_FakeLfasrUpload> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeLfasrUpload._(server);
    server.listen((request) async {
      await request.drain<void>();
      fake.paths.add(request.uri.path);
      try {
        request.response.persistentConnection = false;
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/v2/api/upload') {
          request.response.write('{"code":"10105","message":"not enabled"}');
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      } catch (_) {}
    });
    return fake;
  }

  final HttpServer _server;
  final List<String> paths = <String>[];
  int get port => _server.port;
  Future<void> close() => _server.close(force: true);
}

Future<String> _writeWav(Directory dir, String name, Uint8List wav) async {
  final path = p.join(dir.path, name);
  await File(path).writeAsBytes(wav, flush: true);
  return path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  AppL10n.apply(const Locale('zh'));

  late Directory tempDir;
  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('anker_lfasr_join_');
    addTearDown(() async {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    });
  });

  test('streamed LFASR fallback mirrors transcribeFile for ASCII word text', () async {
    final ws = await _startIatServer('hello', 'world');
    addTearDown(ws.close);
    final http = await _FakeLfasrUpload.start();
    addTearDown(http.close);
    final profile = _profile(wsBase: ws.wsBase, httpPort: http.port);
    final client = AsrHttpClient();
    addTearDown(client.close);
    const adapter = AsrXfyunLfasrAdapter();

    final wav = _wav16k(16000 * 2 * 60);
    final plain = await adapter.transcribeFile(
      profile,
      _secret,
      wav,
      client: client,
    );
    expect(plain.usedIatFallback, isTrue);
    expect(plain.noticeKey, 'settingsAsrFallbackIatNotice');
    expect(plain.text, 'helloworld');

    final path = await _writeWav(tempDir, '7101.wav', wav);
    final file = await LocalPcm16File.open(path);
    final streamed = await adapter.transcribeFileStream(
      profile,
      _secret,
      file,
      client: client,
    );
    expect(streamed.usedIatFallback, isTrue);
    expect(streamed.noticeKey, 'settingsAsrFallbackIatNotice');
    expect(streamed.text, plain.text);
    expect(ws.connections, hasLength(4));
    expect(http.paths, <String>['/v2/api/upload', '/v2/api/upload']);
  });

  test('streamed LFASR fallback mirrors transcribeFile for bracket text (control)', () async {
    final ws = await _startIatServer('seg[0]', 'seg[1]');
    addTearDown(ws.close);
    final http = await _FakeLfasrUpload.start();
    addTearDown(http.close);
    final profile = _profile(wsBase: ws.wsBase, httpPort: http.port);
    final client = AsrHttpClient();
    addTearDown(client.close);
    const adapter = AsrXfyunLfasrAdapter();

    final wav = _wav16k(16000 * 2 * 60);
    final plain = await adapter.transcribeFile(
      profile,
      _secret,
      wav,
      client: client,
    );
    expect(plain.text, 'seg[0]seg[1]');

    final path = await _writeWav(tempDir, '7102.wav', wav);
    final file = await LocalPcm16File.open(path);
    final streamed = await adapter.transcribeFileStream(
      profile,
      _secret,
      file,
      client: client,
    );
    expect(streamed.text, plain.text);
    expect(ws.connections, hasLength(4));
    expect(http.paths, <String>['/v2/api/upload', '/v2/api/upload']);
  });
}
