import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';

typedef _Handler = Future<void> Function(
  HttpRequest request,
  _TestServer server,
);

String _sha256Hex(List<int> bytes) {
  final digest = SHA256Digest();
  final input = Uint8List.fromList(bytes);
  digest.update(input, 0, input.length);
  final output = Uint8List(32);
  digest.doFinal(output, 0);
  final buffer = StringBuffer();
  for (final byte in output) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

List<int> _ggufPayload(int length, {int seed = 1}) {
  final bytes = List<int>.generate(length, (i) => (i * 37 + seed * 53) & 0xff);
  bytes[0] = 0x47;
  bytes[1] = 0x47;
  bytes[2] = 0x55;
  bytes[3] = 0x46;
  return bytes;
}

TranscriptionModel _modelFor(
  List<int> payload, {
  required List<TranscriptionModelSource> sources,
  String id = 'test-model-q4km',
  String fileName = 'test-model-Q4_K_M.gguf',
  String license = 'MIT',
}) => TranscriptionModel(
  id: id,
  displayName: 'Test model',
  family: 'test',
  quant: 'Q4_K_M',
  fileName: fileName,
  bytes: payload.length,
  sha256: _sha256Hex(payload),
  license: license,
  languages: 'test',
  minRamMb: 1,
  tier: 'test',
  recommended: false,
  sources: sources,
);

class _RecordedRequest {
  _RecordedRequest({
    required this.method,
    required this.uri,
    required this.range,
    required this.acceptEncoding,
  });

  final String method;
  final String uri;
  final String? range;
  final String? acceptEncoding;
}

class _TestServer {
  _TestServer._(this._server, _Handler handler) : _handler = handler;

  static Future<_TestServer> start(_Handler handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wrapper = _TestServer._(server, handler);
    server.listen((request) {
      wrapper.requests.add(
        _RecordedRequest(
          method: request.method,
          uri: request.uri.toString(),
          range: request.headers.value(HttpHeaders.rangeHeader),
          acceptEncoding: request.headers.value(
            HttpHeaders.acceptEncodingHeader,
          ),
        ),
      );
      () async {
        try {
          await wrapper._handler(request, wrapper);
        } catch (_) {
          try {
            await request.response.close();
          } catch (_) {}
        }
      }();
    });
    return wrapper;
  }

  final HttpServer _server;
  final _Handler _handler;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];
  final List<Completer<void>> _gates = <Completer<void>>[];

  int get port => _server.port;

  String url(String path) => 'http://127.0.0.1:$port$path';

  Completer<void> newGate() {
    final gate = Completer<void>();
    _gates.add(gate);
    return gate;
  }

  Future<void> close() async {
    for (final gate in _gates) {
      if (!gate.isCompleted) gate.complete();
    }
    await _server.close(force: true);
  }
}

Future<void> _respond(
  HttpRequest request,
  List<int> body, {
  int status = 200,
  int? contentLength,
  bool chunked = false,
  String? contentRange,
}) async {
  final response = request.response;
  response.persistentConnection = false;
  response.bufferOutput = false;
  response.statusCode = status;
  response.headers.contentType = ContentType('application', 'octet-stream');
  if (contentRange != null) {
    response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
  }
  if (!chunked) {
    response.contentLength = contentLength ?? body.length;
  }
  response.add(body);
  await response.close();
}

Future<void> _servePayload(
  HttpRequest request,
  List<int> payload, {
  bool honourRange = true,
}) async {
  final range = request.headers.value(HttpHeaders.rangeHeader);
  if (honourRange && range != null) {
    final match = RegExp(r'^bytes=(\d+)-$').firstMatch(range);
    if (match != null) {
      final start = int.parse(match.group(1)!);
      if (start <= payload.length) {
        final remaining = payload.sublist(start);
        await _respond(
          request,
          remaining,
          status: 206,
          contentRange: 'bytes $start-${payload.length - 1}/${payload.length}',
        );
        return;
      }
    }
  }
  await _respond(request, payload);
}

class _FakePlatform implements ModelTransferPlatform {
  int diskBytes = 1 << 40;
  Object? diskError;
  Map<String, Object?> proxySettings = const <String, Object?>{};
  Object? proxyError;
  int diskCalls = 0;
  int proxyCalls = 0;
  String? lastDiskPath;
  final List<String> activityReasons = <String>[];
  int nextToken = 1;

  @override
  Future<int> availableDiskBytes(String path) async {
    diskCalls++;
    lastDiskPath = path;
    final error = diskError;
    if (error != null) throw error;
    return diskBytes;
  }

  @override
  Future<Map<String, Object?>> systemProxySettings() async {
    proxyCalls++;
    final error = proxyError;
    if (error != null) throw error;
    return proxySettings;
  }

  @override
  Future<int> beginActivity(String reason) async {
    activityReasons.add(reason);
    return nextToken++;
  }

  @override
  Future<void> endActivity(int id) async {}
}

class _RecordingHttpClient implements HttpClient {
  _RecordingHttpClient({HttpClient? inner}) : inner = inner ?? HttpClient();

  final HttpClient inner;
  final List<String Function(Uri)> findProxyFunctions =
      <String Function(Uri)>[];
  final List<bool> autoUncompressValues = <bool>[];

  @override
  set findProxy(String Function(Uri)? f) {
    if (f != null) findProxyFunctions.add(f);
    inner.findProxy = f;
  }

  @override
  set autoUncompress(bool value) {
    autoUncompressValues.add(value);
    inner.autoUncompress = value;
  }

  @override
  set connectionTimeout(Duration? value) => inner.connectionTimeout = value;

  @override
  Future<HttpClientRequest> getUrl(Uri url) => inner.getUrl(url);

  @override
  void close({bool force = false}) => inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

File _finalPath(Directory root, TranscriptionModel model) =>
    File(p.join(root.path, model.id, model.fileName));

File _partPath(Directory root, TranscriptionModel model) =>
    File(p.join(root.path, model.id, '${model.fileName}.part'));

File _manifestPath(Directory root, TranscriptionModel model) =>
    File(p.join(root.path, model.id, 'manifest.json'));

Future<void> _writePart(
  Directory root,
  TranscriptionModel model,
  List<int> bytes,
) async {
  final file = _partPath(root, model);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

Future<void> _waitForState(
  TranscriptionModelStore store,
  String modelId,
  bool Function(TranscriptionModelState state) predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (predicate(store.stateFor(modelId))) return;
  final completer = Completer<void>();
  void listener() {
    if (!completer.isCompleted && predicate(store.stateFor(modelId))) {
      completer.complete();
    }
  }

  store.addListener(listener);
  try {
    await completer.future.timeout(timeout);
  } finally {
    store.removeListener(listener);
  }
}

List<TranscriptionModelStatus> _collapsedStatuses(
  List<TranscriptionModelState> states,
) {
  final result = <TranscriptionModelStatus>[];
  for (final state in states) {
    if (result.isEmpty || result.last != state.status) {
      result.add(state.status);
    }
  }
  return result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory? savedAppRoot;
  late List<_TestServer> servers;
  late List<TranscriptionModelStore> stores;
  HttpOverrides? previousHttpOverrides;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anker_model_store_');
    savedAppRoot = AppPaths.debugRootOverride;
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    servers = <_TestServer>[];
    stores = <TranscriptionModelStore>[];
  });

  tearDown(() async {
    AppPaths.debugRootOverride = savedAppRoot;
    HttpOverrides.global = previousHttpOverrides;
    for (final store in stores) {
      try {
        store.dispose();
      } catch (_) {}
    }
    for (final server in servers) {
      try {
        await server.close();
      } catch (_) {}
    }
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  Future<_TestServer> startServer(_Handler handler) async {
    final server = await _TestServer.start(handler);
    servers.add(server);
    return server;
  }

  TranscriptionModelStore newStore({
    _FakePlatform? platform,
    Directory? rootOverride,
    HttpClient Function()? httpClientFactory,
    DateTime Function()? now,
    Duration bodyIdleTimeout = const Duration(seconds: 30),
    Duration responseHeaderTimeout = const Duration(seconds: 30),
  }) {
    final store = TranscriptionModelStore(
      platform: platform ?? _FakePlatform(),
      rootOverride: rootOverride ?? root,
      httpClientFactory: httpClientFactory,
      now: now,
      bodyIdleTimeout: bodyIdleTimeout,
      responseHeaderTimeout: responseHeaderTimeout,
    );
    stores.add(store);
    return store;
  }

  group('state queries and refresh', () {
    test('fresh store reports notDownloaded with catalog totals', () {
      final store = newStore();
      final model = TranscriptionModelCatalog.byId(
        TranscriptionModelCatalog.defaultModelId,
      )!;
      final state = store.stateOf(model);
      expect(state.modelId, model.id);
      expect(state.status, TranscriptionModelStatus.notDownloaded);
      expect(state.downloadedBytes, 0);
      expect(state.totalBytes, model.bytes);
      expect(state.error, isNull);
      expect(state.isReady, isFalse);
      expect(store.isReady(model.id), isFalse);

      final unknown = store.stateFor('unknown-model');
      expect(unknown.status, TranscriptionModelStatus.notDownloaded);
      expect(unknown.totalBytes, 0);
      expect(unknown.isReady, isFalse);
    });

    test('requiredDiskBytesFor is ceil(bytes * 1.2)', () {
      expect(TranscriptionModelStore.requiredDiskBytesFor(1), 2);
      expect(TranscriptionModelStore.requiredDiskBytesFor(5), 6);
      expect(TranscriptionModelStore.requiredDiskBytesFor(10), 12);
      expect(TranscriptionModelStore.requiredDiskBytesFor(84962880), 101955456);
    });

    test(
      'refresh detects partial files and ignores invalid manifests',
      () async {
        final payload = _ggufPayload(2048);
        final model = _modelFor(
          payload,
          sources: const <TranscriptionModelSource>[
            TranscriptionModelSource.custom(
              url: 'http://127.0.0.1:1/model.gguf',
            ),
          ],
        );
        final store = newStore();
        expect(
          store.stateOf(model).status,
          TranscriptionModelStatus.notDownloaded,
        );

        await _writePart(root, model, payload.sublist(0, 512));
        await store.refresh();
        final partial = store.stateFor(model.id);
        expect(partial.status, TranscriptionModelStatus.notDownloaded);
        expect(partial.downloadedBytes, 512);
        expect(partial.totalBytes, payload.length);
        expect(partial.error, isNull);

        final manifest = _manifestPath(root, model);
        await manifest.parent.create(recursive: true);
        await manifest.writeAsString('{not json');
        await store.refresh();
        expect(await store.readManifest(model.id), isNull);
        expect(await store.readyFile(model), isNull);
        expect(store.isReady(model.id), isFalse);
      },
    );

    test('store without rootOverride writes through AppPaths layout', () async {
      final appRoot = await Directory.systemTemp.createTemp('anker_model_app_');
      AppPaths.debugRootOverride = appRoot;
      final payload = _ggufPayload(1024);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/$modelFileName')),
        ],
      );
      final store = TranscriptionModelStore(platform: _FakePlatform());
      stores.add(store);
      await store.download(model);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      final expected = File(
        p.join(
          appRoot.path,
          'AnkerRecorder',
          'transcription-models',
          model.id,
          model.fileName,
        ),
      );
      expect(await expected.exists(), isTrue);
      expect(await expected.readAsBytes(), payload);
      expect(
        await File(
          p.join(
            appRoot.path,
            'AnkerRecorder',
            'transcription-models',
            model.id,
            'manifest.json',
          ),
        ).exists(),
        isTrue,
      );
      await appRoot.delete(recursive: true);
    });
  });

  group('successful download, manifest and delete', () {
    late List<int> payload;
    late TranscriptionModel model;
    late _FakePlatform platform;
    late TranscriptionModelStore store;
    late _TestServer server;

    setUp(() async {
      payload = _ggufPayload(8192);
      platform = _FakePlatform();
      server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            path: 'test-model-Q4_K_M.gguf',
            baseUrl: 'http://127.0.0.1:${server.port}',
          ),
        ],
      );
      final fixedNow = DateTime(2026, 12, 22, 10, 30);
      store = newStore(platform: platform, now: () => fixedNow);
    });

    test(
      'downloads, verifies, renames atomically and writes manifest',
      () async {
        final recorded = <TranscriptionModelState>[];
        store.addListener(() => recorded.add(store.stateFor(model.id)));

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.ready);
        expect(state.downloadedBytes, payload.length);
        expect(state.totalBytes, payload.length);
        expect(state.error, isNull);
        expect(state.isReady, isTrue);
        expect(store.isReady(model.id), isTrue);

        final statuses = _collapsedStatuses(recorded);
        expect(statuses.first, TranscriptionModelStatus.downloading);
        expect(statuses, contains(TranscriptionModelStatus.verifying));
        expect(statuses.last, TranscriptionModelStatus.ready);
        expect(
          statuses.indexOf(TranscriptionModelStatus.verifying),
          lessThan(statuses.indexOf(TranscriptionModelStatus.ready)),
        );

        expect(server.requests, hasLength(1));
        expect(server.requests.single.method, 'GET');
        expect(server.requests.single.range, isNull);
        expect(server.requests.single.acceptEncoding, 'identity');
        expect(platform.diskCalls, 1);
        expect(platform.lastDiskPath, p.join(root.path, model.id));
        expect(platform.proxyCalls, 0);

        final finalFile = _finalPath(root, model);
        expect(await finalFile.exists(), isTrue);
        expect(await finalFile.readAsBytes(), payload);
        expect(await _partPath(root, model).exists(), isFalse);
        expect(
          await File('${_manifestPath(root, model).path}.tmp').exists(),
          isFalse,
        );

        final ready = await store.readyFile(model);
        expect(ready, isNotNull);
        expect(ready!.path, finalFile.path);
        final manifest = await store.readManifest(model.id);
        expect(manifest, isNotNull);
        expect(manifest!.keys.toSet(), <String>{
          'modelId',
          'sha256',
          'bytes',
          'source',
          'license',
          'downloadedAt',
          'catalogVersion',
        });
        expect(manifest['modelId'], model.id);
        expect(manifest['sha256'], model.sha256);
        expect(manifest['bytes'], payload.length);
        expect(manifest['source'], model.sourceUrls.single);
        expect(manifest['license'], 'MIT');
        expect(
          manifest['downloadedAt'],
          DateTime(2026, 12, 22, 10, 30).toUtc().toIso8601String(),
        );
        expect(
          manifest['catalogVersion'],
          TranscriptionModelCatalog.catalogVersion,
        );
      },
    );

    test('download on a ready model is a no-op without network', () async {
      await store.download(model);
      final requestsBefore = server.requests.length;
      await store.download(model);
      expect(server.requests.length, requestsBefore);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
    });

    test('deleteModel removes the directory and resets state', () async {
      await store.download(model);
      final modelDir = Directory(p.join(root.path, model.id));
      expect(await modelDir.exists(), isTrue);

      await store.deleteModel(model.id);

      expect(await modelDir.exists(), isFalse);
      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.notDownloaded);
      expect(state.downloadedBytes, 0);
      expect(state.totalBytes, payload.length);
      expect(state.error, isNull);
      expect(await store.readyFile(model), isNull);
      expect(store.isReady(model.id), isFalse);
      expect(await store.readManifest(model.id), isNull);
    });

    test('readyFile rejects tampered manifests and size changes', () async {
      await store.download(model);
      final manifestFile = _manifestPath(root, model);
      final valid =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;

      Future<void> expectRejected(Map<String, Object?> tampered) async {
        await manifestFile.writeAsString(jsonEncode(tampered));
        expect(await store.readyFile(model), isNull);
        await store.refresh();
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(store.isReady(model.id), isFalse);
      }

      await expectRejected(<String, Object?>{...valid, 'modelId': 'other'});
      await expectRejected(<String, Object?>{...valid, 'sha256': '0' * 64});
      await expectRejected(<String, Object?>{...valid, 'bytes': 1});
      await expectRejected(<String, Object?>{...valid, 'license': 'MIT-0'});
      await expectRejected(<String, Object?>{...valid, 'source': ''});
      await expectRejected(Map<String, Object?>.from(valid)..remove('source'));
      await expectRejected(
        Map<String, Object?>.from(valid)..remove('downloadedAt'),
      );
      await expectRejected(
        Map<String, Object?>.from(valid)..remove('catalogVersion'),
      );

      await manifestFile.writeAsString('{bad json');
      expect(await store.readManifest(model.id), isNull);
      expect(await store.readyFile(model), isNull);
      await store.refresh();
      expect(store.isReady(model.id), isFalse);

      await manifestFile.writeAsString(jsonEncode(valid));
      await store.refresh();
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(await store.readyFile(model), isNotNull);

      final finalFile = _finalPath(root, model);
      await finalFile.writeAsBytes(<int>[...payload, 0]);
      expect(await store.readyFile(model), isNull);
      await store.refresh();
      expect(
        store.stateFor(model.id).status,
        TranscriptionModelStatus.notDownloaded,
      );

      await finalFile.writeAsBytes(payload.sublist(1));
      expect(await store.readyFile(model), isNull);
      await finalFile.writeAsBytes(payload);
      expect(await store.readyFile(model), isNotNull);
    });

    test('readManifest returns null for absent or invalid ids', () async {
      expect(await store.readManifest('missing-model'), isNull);
      expect(await store.readManifest('../escape'), isNull);
    });
  });

  group('HTTP prechecks and Range resume', () {
    test('200 Content-Length mismatch fails and removes .part', () async {
      final payload = _ggufPayload(4096);
      final badBody = payload.sublist(0, payload.length - 1);
      final server = await startServer((request, server) async {
        await _respond(request, badBody, status: 200);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(state.downloadedBytes, 0);
      expect(await _partPath(root, model).exists(), isFalse);
      expect(await _finalPath(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);
      expect(server.requests, hasLength(1));
    });

    test('missing Content-Length (chunked) fails closed', () async {
      final payload = _ggufPayload(4096);
      final server = await startServer((request, server) async {
        await _respond(request, payload, status: 200, chunked: true);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(await _partPath(root, model).exists(), isFalse);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test('206 Content-Length must equal the remaining bytes', () async {
      final payload = _ggufPayload(8192);
      final prefixLength = 1000;
      final server = await startServer((request, server) async {
        final remaining = payload.sublist(prefixLength);
        await _respond(
          request,
          remaining.sublist(0, remaining.length - 1),
          status: 206,
        );
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await _writePart(root, model, payload.sublist(0, prefixLength));
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(state.downloadedBytes, prefixLength);
      expect(server.requests.single.range, 'bytes=$prefixLength-');
      expect(await _partPath(root, model).exists(), isTrue);
      expect(await _partPath(root, model).length(), prefixLength);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test('206 Content-Range start must match the requested offset', () async {
      final payload = _ggufPayload(8192);
      final prefixLength = 1000;
      final server = await startServer((request, server) async {
        final remaining = payload.sublist(prefixLength);
        await _respond(
          request,
          remaining,
          status: 206,
          contentRange:
              'bytes 0-${payload.length - prefixLength - 1}/${payload.length}',
        );
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await _writePart(root, model, payload.sublist(0, prefixLength));
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(state.downloadedBytes, prefixLength);
      expect(server.requests.single.range, 'bytes=$prefixLength-');
      expect(await _partPath(root, model).exists(), isTrue);
      expect(await _partPath(root, model).length(), prefixLength);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test('206 without a Content-Range header fails closed', () async {
      final payload = _ggufPayload(4096);
      final prefixLength = 500;
      final server = await startServer((request, server) async {
        final remaining = payload.sublist(prefixLength);
        await _respond(request, remaining, status: 206);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await _writePart(root, model, payload.sublist(0, prefixLength));
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(state.downloadedBytes, prefixLength);
      expect(await _partPath(root, model).exists(), isTrue);
      expect(await _partPath(root, model).length(), prefixLength);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test('non-success HTTP status keeps pre-existing .part for resume', () async {
      final payload = _ggufPayload(2048);
      final server = await startServer((request, server) async {
        await _respond(request, utf8.encode('missing'), status: 404);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await _writePart(root, model, payload.sublist(0, 256));
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}404');
      expect(state.downloadedBytes, 256);
      expect(await _partPath(root, model).exists(), isTrue);
      expect(await _partPath(root, model).length(), 256);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test('Range 206 appends to the existing .part file', () async {
      final payload = _ggufPayload(8192);
      final prefixLength = 3000;
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await _writePart(root, model, payload.sublist(0, prefixLength));
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.ready);
      expect(state.downloadedBytes, payload.length);
      expect(server.requests, hasLength(1));
      expect(server.requests.single.range, 'bytes=$prefixLength-');
      expect(await _finalPath(root, model).readAsBytes(), payload);
      expect(await _partPath(root, model).exists(), isFalse);
      final manifest = await store.readManifest(model.id);
      expect(manifest?['source'], server.url('/model.gguf'));
    });

    test('Range 200 rewrites the .part file from offset zero', () async {
      final payload = _ggufPayload(8192);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload, honourRange: false);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final stale = List<int>.filled(1500, 0xAA);
      await _writePart(root, model, stale);
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.ready);
      expect(server.requests.single.range, 'bytes=${stale.length}-');
      final bytes = await _finalPath(root, model).readAsBytes();
      expect(bytes, payload);
      expect(bytes.length, payload.length);
      expect(await _partPath(root, model).exists(), isFalse);
    });

    test('unsolicited 206 without Range fails closed', () async {
      final payload = _ggufPayload(4096);
      final server = await startServer((request, server) async {
        await _respond(request, payload, status: 206);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      await store.download(model);
      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, 'http-status-206');
      expect(await _partPath(root, model).exists(), isFalse);
    });
  });

  group('integrity, disk and failure cleanup', () {
    test(
      'checksum mismatch fails, deletes .part and writes no manifest',
      () async {
        final expected = _ggufPayload(4096, seed: 1);
        final served = _ggufPayload(4096, seed: 2);
        final server = await startServer((request, server) async {
          await _servePayload(request, served);
        });
        final model = _modelFor(
          expected,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        await _writePart(root, model, expected.sublist(0, 1024));
        final store = newStore();
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.checksumMismatch);
        expect(state.downloadedBytes, 0);
        expect(await _partPath(root, model).exists(), isFalse);
        expect(await _finalPath(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test('missing GGUF magic fails even when sha256 matches', () async {
      final payload = _ggufPayload(4096);
      payload[0] = 0x4E;
      payload[1] = 0x4F;
      payload[2] = 0x50;
      payload[3] = 0x45;
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.invalidGguf);
      expect(await _partPath(root, model).exists(), isFalse);
      expect(await _finalPath(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);
    });

    test(
      'network failure keeps a pre-existing .part and never throws',
      () async {
        final payload = _ggufPayload(2048);
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(
              url: 'http://127.0.0.1:$deadPort/model.gguf',
            ),
          ],
        );
        await _writePart(root, model, payload.sublist(0, 500));
        final store = newStore();
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.networkFailed);
        expect(state.downloadedBytes, 500);
        expect(await _partPath(root, model).exists(), isTrue);
        expect(await _partPath(root, model).length(), 500);
        expect(await _finalPath(root, model).exists(), isFalse);
      },
    );

    test(
      'disk preflight rejects below ceil(remaining bytes * 1.2) without requesting',
      () async {
        final payload = _ggufPayload(4096);
        final server = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        final remaining = payload.length - 300;
        final platform = _FakePlatform()
          ..diskBytes =
              TranscriptionModelStore.requiredDiskBytesFor(remaining) - 1;
        await _writePart(root, model, payload.sublist(0, 300));
        final store = newStore(platform: platform);
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.insufficientDiskSpace);
        expect(state.downloadedBytes, 300);
        expect(server.requests, isEmpty);
        expect(platform.diskCalls, 1);
        expect(platform.lastDiskPath, p.join(root.path, model.id));
        expect(await _partPath(root, model).exists(), isTrue);
        expect(await _partPath(root, model).length(), 300);
        expect(await _finalPath(root, model).exists(), isFalse);
      },
    );

    test('disk preflight accepts exactly ceil(remaining bytes * 1.2)', () async {
      final payload = _ggufPayload(4096);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      const prefixLength = 300;
      final platform = _FakePlatform()
        ..diskBytes = TranscriptionModelStore.requiredDiskBytesFor(
          payload.length - prefixLength,
        );
      await _writePart(root, model, payload.sublist(0, prefixLength));
      final store = newStore(platform: platform);
      await store.download(model);

      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(server.requests.single.range, 'bytes=$prefixLength-');
    });

    test('disk preflight accepts exactly ceil(bytes * 1.2)', () async {
      final payload = _ggufPayload(1000);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final required = TranscriptionModelStore.requiredDiskBytesFor(
        payload.length,
      );
      expect(required, 1200);
      final platform = _FakePlatform()..diskBytes = required;
      final store = newStore(platform: platform);
      await store.download(model);

      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(server.requests, hasLength(1));
    });

    test('disk preflight platform failure fails closed', () async {
      final payload = _ggufPayload(1024);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final platform = _FakePlatform()..diskError = StateError('no disk info');
      final store = newStore(platform: platform);
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.diskCheckFailed);
      expect(server.requests, isEmpty);
      expect(await _partPath(root, model).exists(), isFalse);
    });

    test('invalid model fields fail without touching the network', () async {
      final payload = _ggufPayload(1024);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final badSha = TranscriptionModel(
        id: 'bad-model',
        displayName: 'Bad',
        family: 'test',
        quant: 'Q4',
        fileName: 'bad.gguf',
        bytes: payload.length,
        sha256: 'not-a-sha',
        license: 'MIT',
        languages: 'test',
        minRamMb: 1,
        tier: 'test',
        recommended: false,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      await store.download(badSha);
      expect(store.stateFor(badSha.id).status, TranscriptionModelStatus.failed);
      expect(
        store.stateFor(badSha.id).error,
        TranscriptionModelErrors.invalidModel,
      );
      expect(server.requests, isEmpty);

      final badPath = TranscriptionModel(
        id: '../escape',
        displayName: 'Bad',
        family: 'test',
        quant: 'Q4',
        fileName: 'bad.gguf',
        bytes: payload.length,
        sha256: _sha256Hex(payload),
        license: 'MIT',
        languages: 'test',
        minRamMb: 1,
        tier: 'test',
        recommended: false,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      await store.download(badPath);
      expect(
        store.stateFor(badPath.id).status,
        TranscriptionModelStatus.failed,
      );
      expect(
        store.stateFor(badPath.id).error,
        TranscriptionModelErrors.invalidModel,
      );
      expect(server.requests, isEmpty);
    });
  });

  group('cancel, resume and concurrency', () {
    test('cancel keeps .part without throwing and resume completes', () async {
      final payload = _ggufPayload(8192);
      final firstChunk = 2048;
      final gate = Completer<void>();
      final server = await startServer((request, server) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          await _servePayload(request, payload);
          return;
        }
        final response = request.response;
        response.persistentConnection = false;
        response.bufferOutput = false;
        response.contentLength = payload.length;
        response.add(payload.sublist(0, firstChunk));
        await response.flush();
        await gate.future;
        try {
          response.add(payload.sublist(firstChunk));
          await response.close();
        } catch (_) {}
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();

      final downloadFuture = store.download(model);
      await _waitForState(
        store,
        model.id,
        (state) =>
            state.status == TranscriptionModelStatus.downloading &&
            state.downloadedBytes == firstChunk,
      );

      await store.cancel(model.id).timeout(const Duration(seconds: 5));
      await downloadFuture.timeout(const Duration(seconds: 5));
      if (!gate.isCompleted) gate.complete();

      final cancelled = store.stateFor(model.id);
      expect(cancelled.status, TranscriptionModelStatus.notDownloaded);
      expect(cancelled.downloadedBytes, firstChunk);
      expect(cancelled.totalBytes, payload.length);
      expect(cancelled.error, isNull);
      expect(await _partPath(root, model).exists(), isTrue);
      expect(await _partPath(root, model).length(), firstChunk);
      expect(await _finalPath(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);

      await store.download(model);
      final resumed = store.stateFor(model.id);
      expect(resumed.status, TranscriptionModelStatus.ready);
      expect(await _finalPath(root, model).readAsBytes(), payload);
      expect(await _partPath(root, model).exists(), isFalse);
      expect(server.requests, hasLength(2));
      expect(server.requests.last.range, 'bytes=$firstChunk-');
    });

    test(
      'cancel while waiting for response headers completes promptly',
      () async {
        final payload = _ggufPayload(4096);
        final gate = Completer<void>();
        final requestSeen = Completer<void>();
        final server = await startServer((request, server) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          await gate.future;
          try {
            await _servePayload(request, payload);
          } catch (_) {}
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        final store = newStore();
        final downloadFuture = store.download(model);
        await requestSeen.future.timeout(const Duration(seconds: 5));

        await store.cancel(model.id).timeout(const Duration(seconds: 5));
        await downloadFuture.timeout(const Duration(seconds: 5));
        if (!gate.isCompleted) gate.complete();

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.notDownloaded);
        expect(state.downloadedBytes, 0);
        expect(state.error, isNull);
        expect(await _finalPath(root, model).exists(), isFalse);
      },
    );

    test(
      'cancel during verification keeps a full .part and resume skips network',
      () async {
        final payload = _ggufPayload(131072);
        final server = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        final store = newStore();
        Future<void>? cancelFuture;
        var cancelRequested = false;
        void listener() {
          final state = store.stateFor(model.id);
          if (!cancelRequested &&
              state.status == TranscriptionModelStatus.verifying) {
            cancelRequested = true;
            cancelFuture = store.cancel(model.id);
          }
        }

        store.addListener(listener);
        await store.download(model).timeout(const Duration(seconds: 10));
        await cancelFuture?.timeout(const Duration(seconds: 5));
        store.removeListener(listener);

        final cancelled = store.stateFor(model.id);
        expect(cancelled.status, TranscriptionModelStatus.notDownloaded);
        expect(cancelled.downloadedBytes, payload.length);
        expect(cancelled.error, isNull);
        expect(await _partPath(root, model).exists(), isTrue);
        expect(await _partPath(root, model).length(), payload.length);
        expect(await _finalPath(root, model).exists(), isFalse);

        await store.download(model);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests, hasLength(1));
        expect(await _finalPath(root, model).readAsBytes(), payload);
      },
    );

    test('cancel on an idle model is a no-op', () async {
      final store = newStore();
      await store.cancel('missing-model');
      expect(
        store.stateFor('missing-model').status,
        TranscriptionModelStatus.notDownloaded,
      );
    });

    test(
      'duplicate concurrent download joins the in-flight operation',
      () async {
        final payload = _ggufPayload(4096);
        final gate = Completer<void>();
        final requestSeen = Completer<void>();
        final server = await startServer((request, server) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          await gate.future;
          final response = request.response;
          response.persistentConnection = false;
          response.bufferOutput = false;
          response.contentLength = payload.length;
          response.add(payload);
          await response.close();
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        final store = newStore();
        final first = store.download(model);
        await requestSeen.future.timeout(const Duration(seconds: 5));
        final second = store.download(model);
        expect(identical(first, second), isTrue);
        expect(server.requests, hasLength(1));

        gate.complete();
        await Future.wait(<Future<void>>[first, second]);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests, hasLength(1));
      },
    );

    test('deleteModel cancels an active download and removes .part', () async {
      final payload = _ggufPayload(8192);
      final gate = Completer<void>();
      final server = await startServer((request, server) async {
        final response = request.response;
        response.persistentConnection = false;
        response.bufferOutput = false;
        response.contentLength = payload.length;
        response.add(payload.sublist(0, 1024));
        await response.flush();
        await gate.future;
        try {
          response.add(payload.sublist(1024));
          await response.close();
        } catch (_) {}
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      final downloadFuture = store.download(model);
      await _waitForState(
        store,
        model.id,
        (state) =>
            state.status == TranscriptionModelStatus.downloading &&
            state.downloadedBytes == 1024,
      );

      await store.deleteModel(model.id).timeout(const Duration(seconds: 5));
      await downloadFuture.timeout(const Duration(seconds: 5));
      if (!gate.isCompleted) gate.complete();

      expect(
        store.stateFor(model.id).status,
        TranscriptionModelStatus.notDownloaded,
      );
      expect(Directory(p.join(root.path, model.id)).existsSync(), isFalse);
      expect(await _partPath(root, model).exists(), isFalse);
      expect(await _finalPath(root, model).exists(), isFalse);
    });

    test(
      'cancel during a 200 rewrite keeps the resumable .part intact',
      () async {
        final payload = _ggufPayload(8192);
        final stale = payload.sublist(0, 1500);
        final firstChunk = 1024;
        final gate = Completer<void>();
        var attempts = 0;
        final server = await startServer((request, server) async {
          final attempt = attempts++;
          if (attempt > 0) {
            await _servePayload(request, payload);
            return;
          }
          final response = request.response;
          response.persistentConnection = false;
          response.bufferOutput = false;
          response.contentLength = payload.length;
          response.add(payload.sublist(0, firstChunk));
          await response.flush();
          await gate.future;
          try {
            response.add(payload.sublist(firstChunk));
            await response.close();
          } catch (_) {}
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        await _writePart(root, model, stale);
        final store = newStore();

        final downloadFuture = store.download(model);
        await _waitForState(
          store,
          model.id,
          (state) =>
              state.status == TranscriptionModelStatus.downloading &&
              state.downloadedBytes == firstChunk,
          timeout: const Duration(seconds: 5),
        );
        await store.cancel(model.id).timeout(const Duration(seconds: 5));
        await downloadFuture.timeout(const Duration(seconds: 5));
        if (!gate.isCompleted) gate.complete();

        final cancelled = store.stateFor(model.id);
        expect(cancelled.status, TranscriptionModelStatus.notDownloaded);
        expect(cancelled.downloadedBytes, stale.length);
        expect(cancelled.error, isNull);
        expect(await _partPath(root, model).readAsBytes(), stale);
        expect(
          await File('${_partPath(root, model).path}.rewrite').exists(),
          isFalse,
        );
        expect(await _finalPath(root, model).exists(), isFalse);

        await store.download(model);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(await _finalPath(root, model).readAsBytes(), payload);
        expect(server.requests, hasLength(2));
        expect(server.requests.last.range, 'bytes=${stale.length}-');
      },
    );

    test(
      'stalled response body times out as a network failure and keeps .part',
      () async {
        final payload = _ggufPayload(4096);
        final firstChunk = 512;
        final gate = Completer<void>();
        final server = await startServer((request, server) async {
          final response = request.response;
          response.persistentConnection = false;
          response.bufferOutput = false;
          response.contentLength = payload.length;
          response.add(payload.sublist(0, firstChunk));
          await response.flush();
          await gate.future;
          try {
            response.add(payload.sublist(firstChunk));
            await response.close();
          } catch (_) {}
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        final store = newStore(
          bodyIdleTimeout: const Duration(milliseconds: 80),
        );

        await store.download(model).timeout(const Duration(seconds: 5));

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.networkFailed);
        expect(state.downloadedBytes, firstChunk);
        expect(await _partPath(root, model).exists(), isTrue);
        expect(await _partPath(root, model).length(), firstChunk);
        expect(await _finalPath(root, model).exists(), isFalse);
        if (!gate.isCompleted) gate.complete();
      },
    );

    test(
      'stalled response headers time out as a network failure and keep .part',
      () async {
        final payload = _ggufPayload(4096);
        final gate = Completer<void>();
        final requestSeen = Completer<void>();
        final server = await startServer((request, server) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          await gate.future;
          try {
            await _servePayload(request, payload);
          } catch (_) {}
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        await _writePart(root, model, payload.sublist(0, 700));
        final store = newStore(
          responseHeaderTimeout: const Duration(milliseconds: 80),
        );
        final sw = Stopwatch()..start();
        await store.download(model).timeout(const Duration(seconds: 5));
        sw.stop();
        if (!gate.isCompleted) gate.complete();

        final state = store.stateFor(model.id);
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.networkFailed);
        expect(state.downloadedBytes, 700);
        expect(await _partPath(root, model).exists(), isTrue);
        expect(await _partPath(root, model).length(), 700);
        expect(await _finalPath(root, model).exists(), isFalse);
      },
    );

    test(
      'a stale .part longer than the model is discarded before downloading',
      () async {
        final payload = _ggufPayload(1024);
        final server = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: server.url('/model.gguf')),
          ],
        );
        await _writePart(root, model, List<int>.filled(5000, 0x11));
        final store = newStore();
        await store.download(model);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests.single.range, isNull);
        expect(await _finalPath(root, model).readAsBytes(), payload);
      },
    );
  });

  group('mirror URL and source kinds', () {
    test(
      'custom mirror overrides catalog sources and is verified by sha256',
      () async {
        final payload = _ggufPayload(4096);
        final direct = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final mirror = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final badMirror = await startServer((request, server) async {
          await _servePayload(request, _ggufPayload(4096, seed: 9));
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:${direct.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': 1080,
          };
        final store = newStore(platform: platform);
        final mirrorUrl = mirror.url('/custom/model.gguf');
        await store.download(model, mirrorUrl: mirrorUrl);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(direct.requests, isEmpty);
        expect(mirror.requests, hasLength(1));
        expect(platform.proxyCalls, 0);
        expect(await _finalPath(root, model).readAsBytes(), payload);
        expect((await store.readManifest(model.id))?['source'], mirrorUrl);

        await store.deleteModel(model.id);
        await store.download(
          model,
          mirrorUrl: badMirror.url('/custom/bad.gguf'),
        );
        final failed = store.stateFor(model.id);
        expect(failed.status, TranscriptionModelStatus.failed);
        expect(failed.error, TranscriptionModelErrors.checksumMismatch);
        expect(direct.requests, isEmpty);
        expect(platform.proxyCalls, 0);
        expect(await _partPath(root, model).exists(), isFalse);
      },
    );

    test('invalid mirror URLs fail closed without any request', () async {
      final payload = _ggufPayload(1024);
      final server = await startServer((request, server) async {
        await _servePayload(request, payload);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.custom(url: server.url('/model.gguf')),
        ],
      );
      final store = newStore();
      for (final bad in const <String>[
        'ftp://example.com/model.gguf',
        'file:///tmp/model.gguf',
        '/relative/model.gguf',
        'https://',
        'http://invalid host/model.gguf',
        'https://user:pass@example.com/model.gguf',
        'https://token@example.com/model.gguf',
      ]) {
        await _writePart(root, model, payload.sublist(0, 100));
        await store.download(model, mirrorUrl: bad);
        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed, reason: bad);
        expect(
          state.error,
          TranscriptionModelErrors.invalidMirrorUrl,
          reason: bad,
        );
        expect(state.downloadedBytes, 100, reason: bad);
        expect(await _partPath(root, model).exists(), isTrue, reason: bad);
        expect(await _partPath(root, model).length(), 100, reason: bad);
        expect(server.requests, isEmpty, reason: bad);
      }
    });

    test(
      'ModelScope source downloads directly without system proxy retry',
      () async {
        final payload = _ggufPayload(2048);
        final server = await startServer((request, server) async {
          await _respond(request, utf8.encode('bad gateway'), status: 503);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.modelScope(
              repo: 'org/repo',
              path: 'model.gguf',
              baseUrl: 'http://127.0.0.1:${server.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': 1080,
          };
        final store = newStore(platform: platform);
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}503');
        expect(server.requests, hasLength(1));
        expect(platform.proxyCalls, 0);
      },
    );
  });

  group('direct connection and system proxy fallback', () {
    test(
      'default HttpClient is forced DIRECT and does not use proxy settings',
      () async {
        final payload = _ggufPayload(2048);
        final server = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final clients = <_RecordingHttpClient>[];
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:${server.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': 1080,
          };
        final store = newStore(
          platform: platform,
          httpClientFactory: () {
            final client = _RecordingHttpClient();
            clients.add(client);
            return client;
          },
        );
        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(clients, hasLength(1));
        expect(clients.single.findProxyFunctions, hasLength(1));
        expect(
          clients.single.findProxyFunctions.single(
            Uri.parse(
              'https://huggingface.co/test/repo/resolve/main/model.gguf',
            ),
          ),
          'DIRECT',
        );
        expect(clients.single.autoUncompressValues, <bool>[false]);
        expect(platform.proxyCalls, 0);
      },
    );

    test(
      'Hugging Face direct HTTP failure retries once through the system proxy',
      () async {
        final payload = _ggufPayload(4096);
        final direct = await startServer((request, server) async {
          await _respond(request, utf8.encode('try proxy'), status: 503);
        });
        final proxy = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final clients = <_RecordingHttpClient>[];
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:${direct.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': proxy.port,
            'httpsProxy': '127.0.0.1',
            'httpsPort': proxy.port,
          };
        final store = newStore(
          platform: platform,
          httpClientFactory: () {
            final client = _RecordingHttpClient();
            clients.add(client);
            return client;
          },
        );
        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(direct.requests, hasLength(1));
        expect(proxy.requests, hasLength(1));
        expect(
          proxy.requests.single.uri,
          startsWith('http://127.0.0.1:${direct.port}/test/repo/'),
        );
        expect(platform.proxyCalls, 1);
        expect(clients, hasLength(2));
        expect(
          clients[0].findProxyFunctions.single(
            Uri.parse(model.sourceUrls.single),
          ),
          'DIRECT',
        );
        expect(
          clients[1].findProxyFunctions.single(
            Uri.parse(model.sourceUrls.single),
          ),
          'PROXY 127.0.0.1:${proxy.port}',
        );
        expect(
          clients[1].findProxyFunctions.single(
            Uri.parse(
              'https://huggingface.co/test/repo/resolve/main/model.gguf',
            ),
          ),
          'PROXY 127.0.0.1:${proxy.port}',
        );
        expect(await _finalPath(root, model).readAsBytes(), payload);
        expect(
          (await store.readManifest(model.id))?['source'],
          model.sourceUrls.single,
        );
      },
    );

    test(
      'Hugging Face direct connection failure retries through the system proxy',
      () async {
        final payload = _ggufPayload(2048);
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final proxy = await startServer((request, server) async {
          await _servePayload(request, payload);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:$deadPort',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': proxy.port,
          };
        final store = newStore(platform: platform);
        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(proxy.requests, hasLength(1));
        expect(platform.proxyCalls, 1);
        expect(await _finalPath(root, model).readAsBytes(), payload);
      },
    );

    test('proxy retry happens at most once', () async {
      final payload = _ggufPayload(2048);
      final direct = await startServer((request, server) async {
        await _respond(request, utf8.encode('direct fail'), status: 503);
      });
      final proxy = await startServer((request, server) async {
        await _respond(request, utf8.encode('proxy fail'), status: 502);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            path: 'test-model-Q4_K_M.gguf',
            baseUrl: 'http://127.0.0.1:${direct.port}',
          ),
        ],
      );
      final platform = _FakePlatform()
        ..proxySettings = <String, Object?>{
          'httpProxy': '127.0.0.1',
          'httpPort': proxy.port,
        };
      final store = newStore(platform: platform);
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}502');
      expect(direct.requests, hasLength(1));
      expect(proxy.requests, hasLength(1));
      expect(platform.proxyCalls, 1);
      expect(await _partPath(root, model).exists(), isFalse);
    });

    test('empty proxy settings do not retry', () async {
      final payload = _ggufPayload(2048);
      final direct = await startServer((request, server) async {
        await _respond(request, utf8.encode('direct fail'), status: 503);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            path: 'test-model-Q4_K_M.gguf',
            baseUrl: 'http://127.0.0.1:${direct.port}',
          ),
        ],
      );
      final platform = _FakePlatform();
      final store = newStore(platform: platform);
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}503');
      expect(direct.requests, hasLength(1));
      expect(platform.proxyCalls, 1);
    });

    test(
      'socks-only settings report proxy-unsupported without retrying',
      () async {
        final payload = _ggufPayload(2048);
        final direct = await startServer((request, server) async {
          await _respond(request, utf8.encode('direct fail'), status: 503);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:${direct.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'socksProxy': '127.0.0.1',
            'socksPort': 1080,
          };
        final store = newStore(platform: platform);
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.proxyUnsupported);
        expect(direct.requests, hasLength(1));
        expect(platform.proxyCalls, 1);
      },
    );

    test(
      'PAC-only settings report proxy-unsupported without retrying',
      () async {
        final payload = _ggufPayload(2048);
        final direct = await startServer((request, server) async {
          await _respond(request, utf8.encode('direct fail'), status: 503);
        });
        final model = _modelFor(
          payload,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              path: 'test-model-Q4_K_M.gguf',
              baseUrl: 'http://127.0.0.1:${direct.port}',
            ),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{'proxyAutoConfig': true};
        final store = newStore(platform: platform);
        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.proxyUnsupported);
        expect(direct.requests, hasLength(1));
        expect(platform.proxyCalls, 1);
      },
    );

    test('integrity failures are not retried through the proxy', () async {
      final expected = _ggufPayload(2048, seed: 1);
      final served = _ggufPayload(2048, seed: 2);
      final direct = await startServer((request, server) async {
        await _servePayload(request, served);
      });
      final proxy = await startServer((request, server) async {
        await _servePayload(request, expected);
      });
      final model = _modelFor(
        expected,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            path: 'test-model-Q4_K_M.gguf',
            baseUrl: 'http://127.0.0.1:${direct.port}',
          ),
        ],
      );
      final platform = _FakePlatform()
        ..proxySettings = <String, Object?>{
          'httpProxy': '127.0.0.1',
          'httpPort': proxy.port,
        };
      final store = newStore(platform: platform);
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.checksumMismatch);
      expect(direct.requests, hasLength(1));
      expect(proxy.requests, isEmpty);
      expect(platform.proxyCalls, 0);
    });

    test('proxy settings read failure does not throw or retry', () async {
      final payload = _ggufPayload(1024);
      final direct = await startServer((request, server) async {
        await _respond(request, utf8.encode('direct fail'), status: 503);
      });
      final model = _modelFor(
        payload,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            path: 'test-model-Q4_K_M.gguf',
            baseUrl: 'http://127.0.0.1:${direct.port}',
          ),
        ],
      );
      final platform = _FakePlatform()..proxyError = StateError('boom');
      final store = newStore(platform: platform);
      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}503');
      expect(direct.requests, hasLength(1));
      expect(platform.proxyCalls, 1);
    });
  });
}

const String modelFileName = 'test-model-Q4_K_M.gguf';
