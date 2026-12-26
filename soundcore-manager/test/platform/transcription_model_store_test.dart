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

const String _testRevision = '0123456789abcdef0123456789abcdef01234567';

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

List<int> _payload(int length, {int seed = 1}) =>
    List<int>.generate(length, (i) => (i * 37 + seed * 53) & 0xff);

Map<String, List<int>> _qwenFiles({List<int>? weights}) => <String, List<int>>{
  'config.json': utf8.encode(
    jsonEncode(<String, Object?>{'model_type': 'qwen3_asr'}),
  ),
  'tokenizer_config.json': utf8.encode('{}'),
  'vocab.json': utf8.encode('{}'),
  'merges.txt': utf8.encode('#version\n'),
  'model.safetensors': weights ?? _payload(2048, seed: 1),
};

Map<String, List<int>> _nestedWhisperFiles({List<int>? weights}) =>
    <String, List<int>>{
      ..._whisperFiles(weights: weights),
      'nested/tokenizer.json': utf8.encode('{"a":1}'),
    };

Map<String, List<int>> _whisperFiles({List<int>? weights}) =>
    <String, List<int>>{
      'config.json': utf8.encode(
        jsonEncode(<String, Object?>{'model_type': 'whisper'}),
      ),
      'tokenizer.json': utf8.encode('{}'),
      'tokenizer_config.json': utf8.encode('{}'),
      'vocab.json': utf8.encode('{}'),
      'merges.txt': utf8.encode('#version\n'),
      'normalizer.json': utf8.encode('{}'),
      'added_tokens.json': utf8.encode('{}'),
      'special_tokens_map.json': utf8.encode('{}'),
      'model.safetensors': weights ?? _payload(1536, seed: 5),
    };

TranscriptionModel _modelFor({
  required Map<String, List<int>> files,
  required List<TranscriptionModelSource> sources,
  String id = 'test-model',
  String family = 'qwen3_asr',
  String quant = '8bit',
  String license = 'MIT',
  String repo = 'test/repo',
  String revision = _testRevision,
  String displayName = 'Test model',
  int minRamMb = 1,
  String tier = 'test',
  bool recommended = false,
  List<TranscriptionModelFile>? pinnedFiles,
}) {
  final pinned =
      pinnedFiles ??
      <TranscriptionModelFile>[
        for (final entry in files.entries)
          TranscriptionModelFile(
            path: entry.key,
            bytes: entry.value.length,
            sha256: _sha256Hex(entry.value),
            required: true,
          ),
      ];
  return TranscriptionModel(
    id: id,
    displayName: displayName,
    family: family,
    quant: quant,
    license: license,
    languages: const <String>['en'],
    minRamMb: minRamMb,
    tier: tier,
    recommended: recommended,
    supportsContext: false,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    repo: repo,
    revision: revision,
    files: pinned,
    sources: sources,
  );
}

TranscriptionModelSource _customSource(
  _TestServer server, {
  String root = '',
}) => TranscriptionModelSource.custom(url: server.url(root));

TranscriptionModelSource _hfSource(
  _TestServer server, {
  String repo = 'test/repo',
  String revision = _testRevision,
}) => TranscriptionModelSource.huggingFace(
  repo: repo,
  revision: revision,
  baseUrl: server.url(''),
);

TranscriptionModelSource _modelScopeSource(
  _TestServer server, {
  String repo = 'org/repo',
  String revision = _testRevision,
}) => TranscriptionModelSource.modelScope(
  repo: repo,
  revision: revision,
  baseUrl: server.url(''),
);

class _RecordedRequest {
  _RecordedRequest({
    required this.method,
    required this.uri,
    required this.path,
    required this.range,
    required this.acceptEncoding,
  });

  final String method;
  final String uri;
  final String path;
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
          path: request.uri.path,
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

  int get port => _server.port;

  String url(String path) => 'http://127.0.0.1:$port$path';

  Future<void> close() async {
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
  String? contentEncoding,
}) async {
  final response = request.response;
  response.persistentConnection = false;
  response.bufferOutput = false;
  response.statusCode = status;
  response.headers.contentType = ContentType('application', 'octet-stream');
  if (contentRange != null) {
    response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
  }
  if (contentEncoding != null) {
    response.headers.set(HttpHeaders.contentEncodingHeader, contentEncoding);
  }
  if (!chunked) {
    response.contentLength = contentLength ?? body.length;
  }
  response.add(body);
  await response.close();
}

Future<void> _respondRedirect(
  HttpRequest request,
  int status,
  String location, {
  List<int> body = const <int>[],
}) async {
  final response = request.response;
  response.persistentConnection = false;
  response.bufferOutput = false;
  response.statusCode = status;
  response.headers.set(HttpHeaders.locationHeader, location);
  response.contentLength = body.length;
  if (body.isNotEmpty) response.add(body);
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

String? _relativeToPrefix(String path, String prefix) {
  if (prefix.isEmpty) {
    if (!path.startsWith('/')) return null;
    return path.substring(1);
  }
  final normalized = prefix.endsWith('/') ? prefix : '$prefix/';
  if (!path.startsWith(normalized)) return null;
  return path.substring(normalized.length);
}

Future<void> _serveDirectory(
  HttpRequest request,
  Map<String, List<int>> files, {
  String prefix = '',
  bool honourRange = true,
}) async {
  final relative = _relativeToPrefix(request.uri.path, prefix);
  final payload = relative == null ? null : files[relative];
  if (payload == null) {
    await _respond(request, utf8.encode('missing'), status: 404);
    return;
  }
  await _servePayload(request, payload, honourRange: honourRange);
}

Future<void> _serveGatedDirectory(
  HttpRequest request,
  Map<String, List<int>> files,
  Completer<void> gate, {
  String prefix = '',
  int firstChunk = 256,
}) async {
  final relative = _relativeToPrefix(request.uri.path, prefix);
  final payload = relative == null ? null : files[relative];
  if (payload == null) {
    await _respond(request, utf8.encode('missing'), status: 404);
    return;
  }
  final response = request.response;
  response.persistentConnection = false;
  response.bufferOutput = false;
  response.contentLength = payload.length;
  final initialLength = payload.length < firstChunk
      ? payload.length
      : firstChunk;
  response.add(payload.sublist(0, initialLength));
  await response.flush();
  await gate.future;
  try {
    if (initialLength < payload.length) {
      response.add(payload.sublist(initialLength));
    }
    await response.close();
  } catch (_) {}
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

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> _values = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => _values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse(
    this.contentLength,
    this._chunks, {
    this.statusCode = HttpStatus.ok,
  });

  @override
  final int contentLength;
  final List<List<int>> _chunks;

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  final int statusCode;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.fromIterable(_chunks).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._response);

  final _FakeResponse _response;

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => _response;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Serves every pinned file from memory, but declares the weights file at its
/// expected length while streaming one extra byte to exercise sizeMismatch.
class _OversizedWeightsHttpClient implements HttpClient {
  _OversizedWeightsHttpClient(this.files);

  final Map<String, List<int>> files;

  @override
  set findProxy(String Function(Uri)? f) {}

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final path = url.pathSegments.join('/');
    final bytes = files[path];
    if (bytes == null) {
      return _FakeRequest(_FakeResponse(0, <List<int>>[]));
    }
    if (path == 'model.safetensors') {
      return _FakeRequest(
        _FakeResponse(bytes.length, <List<int>>[
          bytes,
          <int>[0xAA],
        ]),
      );
    }
    return _FakeRequest(_FakeResponse(bytes.length, <List<int>>[bytes]));
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

_FakeResponse _fakeRedirectResponse(int status, String? location) {
  final response = _FakeResponse(
    0,
    const <List<int>>[],
    statusCode: status,
  );
  if (location != null) {
    response.headers.set(HttpHeaders.locationHeader, location);
  }
  return response;
}

class _ScriptedHttpClient implements HttpClient {
  _ScriptedHttpClient(this._responses);

  final List<_FakeResponse> _responses;
  final List<Uri> requested = <Uri>[];

  @override
  set findProxy(String Function(Uri)? f) {}

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requested.add(url);
    if (_responses.isEmpty) {
      throw StateError('unexpected request to $url');
    }
    return _FakeRequest(_responses.removeAt(0));
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedReadyDirectoryStore extends TranscriptionModelStore {
  _GatedReadyDirectoryStore({
    required super.rootOverride,
    required this.gateModelId,
  });

  final String gateModelId;
  final Completer<void> readyStarted = Completer<void>();
  final Completer<void> gate = Completer<void>();
  int _gateModelReadyCalls = 0;
  bool _gated = false;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async {
    if (model.id == gateModelId) _gateModelReadyCalls++;
    final result = await super.readyDirectory(model);
    // refresh() calls readyDirectory once for this model inside
    // _migrateAndCleanup and again from its state-scan loop. Gate the second
    // (loop) call so deleting the model while paused changes state and bumps
    // the generation counter; a refresh without generation guards would
    // overwrite that newer state with the non-null pre-delete result below.
    if (model.id == gateModelId &&
        _gateModelReadyCalls == 2 &&
        !_gated) {
      _gated = true;
      if (!readyStarted.isCompleted) readyStarted.complete();
      await gate.future;
    }
    return result;
  }
}

Directory _modelRoot(Directory root, TranscriptionModel model) =>
    Directory(p.join(root.path, model.id));

Directory _readyDir(Directory root, TranscriptionModel model) =>
    Directory(p.join(root.path, model.id, 'model'));

File _contentFile(
  Directory root,
  TranscriptionModel model,
  String relativePath,
) => File(
  p.joinAll(<String>[root.path, model.id, 'model', ...relativePath.split('/')]),
);

File _manifestPath(Directory root, TranscriptionModel model) =>
    File(p.join(root.path, model.id, 'manifest.json'));

File _manifestTempPath(Directory root, TranscriptionModel model) =>
    File('${_manifestPath(root, model).path}.tmp');

Directory _stagingRoot(Directory root, TranscriptionModel model) =>
    Directory(p.join(root.path, model.id, '.staging'));

File _stagingStagedFile(
  Directory root,
  TranscriptionModel model,
  String runId,
  String relativePath,
) => File(
  p.joinAll(<String>[
    root.path,
    model.id,
    '.staging',
    ...relativePath.split('/'),
  ]),
);

File _stagingPartFile(
  Directory root,
  TranscriptionModel model,
  String runId,
  String relativePath,
) => File('${_stagingStagedFile(root, model, runId, relativePath).path}.part');

Directory _trashRoot(Directory root, TranscriptionModel model) =>
    Directory(p.join(root.path, model.id, '.trash'));

Directory _rootTrash(Directory root) => Directory(p.join(root.path, '.trash'));

Future<void> _writeStagedPart(
  Directory root,
  TranscriptionModel model,
  String runId,
  String relativePath,
  List<int> bytes,
) async {
  final file = _stagingPartFile(root, model, runId, relativePath);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

Future<void> _writeStagedFile(
  Directory root,
  TranscriptionModel model,
  String runId,
  String relativePath,
  List<int> bytes,
) async {
  final file = _stagingStagedFile(root, model, runId, relativePath);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

Future<int> _stagedBytesOnDisk(
  Directory root,
  TranscriptionModel model,
) async {
  var total = 0;
  for (final entry in model.files) {
    for (final file in <File>[
      _stagingStagedFile(root, model, '', entry.path),
      _stagingPartFile(root, model, '', entry.path),
    ]) {
      if (await file.exists()) total += await file.length();
    }
  }
  return total;
}

Future<void> _seedExistingModel(
  Directory root,
  TranscriptionModel model, {
  String marker = 'old-model-bytes',
}) async {
  final ready = _readyDir(root, model);
  await ready.create(recursive: true);
  await File(p.join(ready.path, 'config.json'))
      .writeAsString(jsonEncode(<String, Object?>{'model_type': model.family}));
  await File(p.join(ready.path, 'old-marker.bin'))
      .writeAsBytes(utf8.encode(marker), flush: true);
  final markerBytes = utf8.encode(marker);
  final manifest = <String, Object?>{
    'schema': 2,
    'modelId': model.id,
    'catalogVersion': '2',
    'repo': model.repo,
    'revision': 'old-revision',
    'license': model.license,
    'source': 'mirror',
    'downloadedAt': '2026-01-01T00:00:00.000Z',
    'fileCount': 1,
    'bytes': markerBytes.length,
    'files': <Map<String, Object?>>[
      <String, Object?>{
        'path': 'old-marker.bin',
        'bytes': markerBytes.length,
        'sha256': _sha256Hex(markerBytes),
      },
    ],
    'entry': <String, Object?>{'family': model.family, 'config': 'config.json'},
  };
  await _manifestPath(
    root,
    model,
  ).writeAsString(jsonEncode(manifest), flush: true);
}

Future<void> _waitForState(
  TranscriptionModelStore store,
  String modelId,
  bool Function(TranscriptionModelState state) predicate, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate(store.stateFor(modelId))) {
    if (DateTime.now().isAfter(deadline)) {
      fail(
        'timed out waiting for $modelId state; '
        'last=${store.stateFor(modelId)}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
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
  var modelCounter = 0;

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
    Duration fileRetryBaseDelay = const Duration(milliseconds: 100),
  }) {
    final store = TranscriptionModelStore(
      platform: platform ?? _FakePlatform(),
      rootOverride: rootOverride ?? root,
      httpClientFactory: httpClientFactory,
      now: now,
      bodyIdleTimeout: bodyIdleTimeout,
      responseHeaderTimeout: responseHeaderTimeout,
      fileRetryBaseDelay: fileRetryBaseDelay,
    );
    stores.add(store);
    return store;
  }

  Future<TranscriptionModel> expectStructuralFailure({
    required Map<String, List<int>> files,
    required String expectedError,
    String family = 'qwen3_asr',
  }) async {
    final server = await startServer((request, _) async {
      await _serveDirectory(request, files);
    });
    final model = _modelFor(
      id: 'structural-${modelCounter++}',
      family: family,
      files: files,
      sources: <TranscriptionModelSource>[_customSource(server)],
    );
    final store = newStore();
    await store.download(model);
    final state = store.stateFor(model.id);
    expect(state.status, TranscriptionModelStatus.failed);
    expect(state.error, expectedError);
    expect(state.downloadedBytes, 0);
    expect(await _readyDir(root, model).exists(), isFalse);
    expect(await _manifestPath(root, model).exists(), isFalse);
    expect(await _stagingRoot(root, model).exists(), isFalse);
    return model;
  }

  group('state queries, manifest and refresh', () {
    test('fresh store reports notDownloaded with catalog totals', () {
      final store = newStore();
      final model = TranscriptionModelCatalog.byId(
        TranscriptionModelCatalog.defaultModelId,
      )!;
      expect(model.id, 'qwen3-asr-0.6b-8bit');
      expect(model.bytes, 1010771234);

      final state = store.stateOf(model);
      expect(state.modelId, model.id);
      expect(state.status, TranscriptionModelStatus.notDownloaded);
      expect(state.downloadedBytes, 0);
      expect(state.totalBytes, model.bytes);
      expect(state.error, isNull);
      expect(state.isReady, isFalse);
      expect(store.isReady(model.id), isFalse);

      final defaultWithoutState = store.stateFor(
        TranscriptionModelCatalog.defaultModelId,
      );
      expect(
        defaultWithoutState.status,
        TranscriptionModelStatus.notDownloaded,
      );
      expect(defaultWithoutState.totalBytes, model.bytes);

      final unknown = store.stateFor('unknown-model');
      expect(unknown.status, TranscriptionModelStatus.notDownloaded);
      expect(unknown.totalBytes, 0);
      expect(unknown.isReady, isFalse);
    });

    test('requiredDiskBytesFor is ceil(bytes * 1.2)', () {
      expect(TranscriptionModelStore.requiredDiskBytesFor(1), 2);
      expect(TranscriptionModelStore.requiredDiskBytesFor(5), 6);
      expect(TranscriptionModelStore.requiredDiskBytesFor(10), 12);
      expect(
        TranscriptionModelStore.requiredDiskBytesFor(1010771234),
        1212925481,
      );
      expect(
        TranscriptionModelStore.requiredDiskBytesFor(2467856503),
        2961427804,
      );
      expect(
        TranscriptionModelStore.requiredDiskBytesFor(568348043),
        682017652,
      );
      expect(
        TranscriptionModelStore.requiredDiskBytesFor(1288403898),
        1546084678,
      );
      expect(
        TranscriptionModelStore.requiredDiskBytesFor(868345830),
        1042014996,
      );
    });

    test('describes the new model-directory error codes', () {
      expect(TranscriptionModelErrors.invalidModelDir, 'invalid-model-dir');
      expect(TranscriptionModelErrors.missingFile, 'missing-file');
      expect(
        describeTranscriptionModelError(
          TranscriptionModelErrors.invalidModelDir,
        ).kind,
        TranscriptionModelErrorKind.invalidFile,
      );
      expect(
        describeTranscriptionModelError(TranscriptionModelErrors.missingFile)
            .kind,
        TranscriptionModelErrorKind.invalidFile,
      );
      expect(
        describeTranscriptionModelError('invalid-gguf').kind,
        TranscriptionModelErrorKind.generic,
      );
      expect(
        describeTranscriptionModelError('http-status-404').kind,
        TranscriptionModelErrorKind.httpStatus,
      );
      expect(
        describeTranscriptionModelError('http-status-404').httpStatus,
        404,
      );
      expect(TranscriptionModelErrors.sizeMismatch, 'size-mismatch');
      expect(
        describeTranscriptionModelError(TranscriptionModelErrors.sizeMismatch)
            .kind,
        TranscriptionModelErrorKind.sizeMismatch,
      );
      expect(
        describeTranscriptionModelError(
          TranscriptionModelErrors.contentLengthMismatch,
        ).kind,
        TranscriptionModelErrorKind.contentLengthMismatch,
      );
      expect(
        describeTranscriptionModelError(
          TranscriptionModelErrors.checksumMismatch,
        ).kind,
        TranscriptionModelErrorKind.checksumMismatch,
      );
      final storeSource = File('lib/platform/transcription_model_store.dart')
          .readAsStringSync();
      expect(storeSource, isNot(contains('invalid-gguf')));
      expect(storeSource, isNot(contains('invalidGguf')));
      expect(storeSource, isNot(contains('_hasGgufMagic')));
    });

    test(
      'readManifest returns null for absent, invalid or corrupt entries',
      () async {
        final store = newStore();
        expect(await store.readManifest('missing-model'), isNull);
        expect(await store.readManifest('../escape'), isNull);

        final files = _qwenFiles();
        final model = _modelFor(
          files: files,
          sources: const <TranscriptionModelSource>[],
        );
        final modelRoot = _modelRoot(root, model);
        await modelRoot.create(recursive: true);
        await _manifestPath(root, model).writeAsString('{not json');
        expect(await store.readManifest(model.id), isNull);
        await _manifestPath(root, model).writeAsString('[]');
        expect(await store.readManifest(model.id), isNull);
        await _manifestPath(root, model).writeAsString('"string"');
        expect(await store.readManifest(model.id), isNull);
      },
    );
  });

  group('multi-file download, manifest and readyDirectory', () {
    test(
      'downloads all files, transitions states and writes schema-2 manifest',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_hfSource(server)],
        );
        final platform = _FakePlatform();
        final fixedNow = DateTime.utc(2026, 12, 22, 10, 30);
        final store = newStore(platform: platform, now: () => fixedNow);
        final recorded = <TranscriptionModelState>[];
        store.addListener(() => recorded.add(store.stateFor(model.id)));

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.ready);
        expect(state.downloadedBytes, model.bytes);
        expect(state.totalBytes, model.bytes);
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

        expect(server.requests, hasLength(files.length));
        for (final request in server.requests) {
          expect(request.method, 'GET');
          expect(request.range, isNull);
          expect(request.acceptEncoding, 'identity');
          expect(
            request.path,
            startsWith('/test/repo/resolve/$_testRevision/'),
          );
        }
        expect(server.requests.map((request) => request.path).toSet(), <String>{
          for (final path in files.keys)
            '/test/repo/resolve/$_testRevision/$path',
        });
        expect(platform.diskCalls, 1);
        expect(platform.lastDiskPath, p.join(root.path, model.id));
        expect(platform.proxyCalls, 0);

        for (final entry in files.entries) {
          final content = _contentFile(root, model, entry.key);
          expect(await content.exists(), isTrue, reason: entry.key);
          expect(await content.readAsBytes(), entry.value, reason: entry.key);
        }
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _trashRoot(root, model).exists(), isFalse);
        expect(await _manifestTempPath(root, model).exists(), isFalse);
        final modelEntries = await _modelRoot(
          root,
          model,
        ).list(followLinks: false).map((e) => p.basename(e.path)).toSet();
        expect(modelEntries, <String>{'model', 'manifest.json'});

        final ready = await store.readyDirectory(model);
        expect(ready, isNotNull);
        expect(ready!.path, _readyDir(root, model).path);
        expect(await ready.exists(), isTrue);

        final manifest = await store.readManifest(model.id);
        expect(manifest, isNotNull);
        expect(manifest!.keys.toSet(), <String>{
          'schema',
          'modelId',
          'catalogVersion',
          'repo',
          'revision',
          'license',
          'source',
          'downloadedAt',
          'fileCount',
          'bytes',
          'files',
          'entry',
        });
        expect(manifest['schema'], 2);
        expect(manifest['modelId'], model.id);
        expect(
          manifest['catalogVersion'],
          TranscriptionModelCatalog.catalogVersion,
        );
        expect(manifest['catalogVersion'], '2');
        expect(manifest['repo'], model.repo);
        expect(manifest['revision'], model.revision);
        expect(manifest['license'], 'MIT');
        expect(manifest['source'], 'huggingface');
        expect(manifest['downloadedAt'], fixedNow.toIso8601String());
        expect(manifest['fileCount'], model.files.length);
        expect(manifest['bytes'], model.bytes);
        final manifestFiles = manifest['files']! as List<Object?>;
        expect(manifestFiles, hasLength(model.files.length));
        for (var i = 0; i < model.files.length; i++) {
          final entry = manifestFiles[i];
          expect(entry, isA<Map>());
          final map = Map<String, Object?>.from(entry! as Map);
          expect(map.keys.toSet(), <String>{'path', 'bytes', 'sha256'});
          expect(map['path'], model.files[i].path);
          expect(map['bytes'], model.files[i].bytes);
          expect(map['sha256'], model.files[i].sha256);
        }
        final entry = Map<String, Object?>.from(manifest['entry']! as Map);
        expect(entry.keys.toSet(), <String>{'family', 'config'});
        expect(entry['family'], model.family);
        expect(entry['config'], 'config.json');
      },
    );

    test('accepts all supported model family directory layouts', () async {
      final cases = <(String, String, Map<String, List<int>>)>[
        ('qwen-ok', 'qwen3_asr', _qwenFiles()),
        ('whisper-ok', 'whisper', _whisperFiles()),
        ('whisper-nested-ok', 'whisper', _nestedWhisperFiles()),
      ];
      for (final (id, family, files) in cases) {
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: '$id-${modelCounter++}',
          family: family,
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(model);
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.ready,
          reason: family,
        );
        expect(await store.readyDirectory(model), isNotNull, reason: family);
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
            reason: '$family: ${entry.key}',
          );
        }
        final manifest = await store.readManifest(model.id);
        expect(manifest?['files'], hasLength(files.length));
        expect(manifest?['source'], 'mirror');
      }
    });

    test('accepts a sharded index that lists existing shard files', () async {
      final files = _qwenFiles();
      files.remove('model.safetensors');
      files['model.safetensors.index.json'] = utf8.encode(
        jsonEncode(<String, Object?>{
          'weight_map': <String, Object?>{
            'w1': 'shard-0001.safetensors',
            'w2': 'shard-0001.safetensors',
          },
        }),
      );
      final shard = _payload(700, seed: 7);
      files['shard-0001.safetensors'] = shard;
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'sharded-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      await store.download(model);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(
        await _contentFile(root, model, 'shard-0001.safetensors').readAsBytes(),
        shard,
      );
    });

    test('download on a ready model is a no-op without network', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      await store.download(model);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      final requestsBefore = server.requests.length;

      await store.download(model);

      expect(server.requests.length, requestsBefore);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
    });

    test('deleteModel removes the model directory and resets state', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      await store.download(model);
      expect(await _modelRoot(root, model).exists(), isTrue);
      final rootTrash = _rootTrash(root);
      await rootTrash.create(recursive: true);
      await File(p.join(rootTrash.path, 'stale')).writeAsString('stale');

      await store.deleteModel(model.id);

      expect(await _modelRoot(root, model).exists(), isFalse);
      expect(await rootTrash.exists(), isFalse);
      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.notDownloaded);
      expect(state.downloadedBytes, 0);
      expect(state.totalBytes, model.bytes);
      expect(state.error, isNull);
      expect(await store.readyDirectory(model), isNull);
      expect(store.isReady(model.id), isFalse);
      expect(await store.readManifest(model.id), isNull);
    });

    test('readyDirectory rejects every manifest field mismatch', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      await store.download(model);
      final manifestFile = _manifestPath(root, model);
      final valid = Map<String, Object?>.from(
        jsonDecode(await manifestFile.readAsString()) as Map,
      );
      expect(await store.readyDirectory(model), isNotNull);

      Map<String, Object?> clone() =>
          Map<String, Object?>.from(jsonDecode(jsonEncode(valid)) as Map);

      final tamperedCases = <String, Map<String, Object?>>{};
      void add(String name, void Function(Map<String, Object?> m) mutate) {
        final copy = clone();
        mutate(copy);
        tamperedCases[name] = copy;
      }

      void mutateFirstFile(
        Map<String, Object?> manifest,
        void Function(Map<String, Object?> file) mutateFile,
      ) {
        final list = (manifest['files']! as List<Object?>)
            .map((e) => Map<String, Object?>.from(e! as Map))
            .toList();
        mutateFile(list.first);
        manifest['files'] = list;
      }

      add('schema-1', (m) => m['schema'] = 1);
      add('schema-3', (m) => m['schema'] = 3);
      add('schema-string', (m) => m['schema'] = '2');
      add('schema-missing', (m) => m.remove('schema'));
      add('catalogVersion-1', (m) => m['catalogVersion'] = '1');
      add('catalogVersion-int', (m) => m['catalogVersion'] = 2);
      add('catalogVersion-3', (m) => m['catalogVersion'] = '3');
      add('catalogVersion-missing', (m) => m.remove('catalogVersion'));
      add('modelId-other', (m) => m['modelId'] = 'other');
      add('repo-other', (m) => m['repo'] = 'other/repo');
      add('revision-other', (m) => m['revision'] = 'f' * 40);
      add('license-other', (m) => m['license'] = 'MIT-0');
      add('source-empty', (m) => m['source'] = '');
      add('source-unknown', (m) => m['source'] = 'ftp');
      add('source-int', (m) => m['source'] = 1);
      add('source-missing', (m) => m.remove('source'));
      add('downloadedAt-empty', (m) => m['downloadedAt'] = '');
      add('downloadedAt-int', (m) => m['downloadedAt'] = 1);
      add('downloadedAt-missing', (m) => m.remove('downloadedAt'));
      add('fileCount-mismatch', (m) => m['fileCount'] = files.length + 1);
      add('bytes-mismatch', (m) => m['bytes'] = 1);
      add('files-missing-entry', (m) {
        m['files'] = (m['files']! as List<Object?>).sublist(
          0,
          (m['files']! as List<Object?>).length - 1,
        );
      });
      add('files-extra-entry', (m) {
        final list = (m['files']! as List<Object?>).toList();
        list.add(<String, Object?>{
          'path': 'extra.bin',
          'bytes': 1,
          'sha256': 'a' * 64,
        });
        m['files'] = list;
      });
      add('files-wrong-path', (m) {
        mutateFirstFile(m, (f) => f['path'] = 'other.json');
      });
      add('files-wrong-bytes', (m) {
        mutateFirstFile(m, (f) => f['bytes'] = 1);
      });
      add('files-wrong-sha', (m) {
        mutateFirstFile(m, (f) => f['sha256'] = '0' * 64);
      });
      add('files-non-map', (m) {
        final list = (m['files']! as List<Object?>).toList();
        list[0] = 'not-a-map';
        m['files'] = list;
      });
      add('files-reordered', (m) {
        final list = (m['files']! as List<Object?>).toList();
        final first = list.removeAt(0);
        list.add(first);
        m['files'] = list;
      });
      add('entry-family-other', (m) {
        m['entry'] = <String, Object?>{
          'family': 'other',
          'config': 'config.json',
        };
      });
      add('entry-config-other', (m) {
        m['entry'] = <String, Object?>{
          'family': model.family,
          'config': 'other.json',
        };
      });
      add('entry-non-map', (m) => m['entry'] = 'entry');
      add('entry-missing', (m) => m.remove('entry'));

      for (final entry in tamperedCases.entries) {
        await manifestFile.writeAsString(jsonEncode(entry.value));
        expect(await store.readyDirectory(model), isNull, reason: entry.key);
        await manifestFile.writeAsString(jsonEncode(valid));
      }
      expect(await store.readyDirectory(model), isNotNull);

      await manifestFile.writeAsString('{bad json');
      expect(await store.readManifest(model.id), isNull);
      expect(await store.readyDirectory(model), isNull);
      await manifestFile.writeAsString(jsonEncode(valid));
      expect(await store.readyDirectory(model), isNotNull);
    });

    test(
      'readyDirectory rejects missing files, byte changes and non-directories',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(model);
        expect(await store.readyDirectory(model), isNotNull);

        final configFile = _contentFile(root, model, 'config.json');
        final original = await configFile.readAsBytes();
        await configFile.delete();
        expect(await store.readyDirectory(model), isNull);
        await configFile.writeAsBytes(original);
        expect(await store.readyDirectory(model), isNotNull);

        await configFile.writeAsBytes(<int>[...original, 0]);
        expect(await store.readyDirectory(model), isNull);
        await configFile.writeAsBytes(original.sublist(1));
        expect(await store.readyDirectory(model), isNull);
        await configFile.writeAsBytes(original);
        expect(await store.readyDirectory(model), isNotNull);

        final derived = File(
          p.join(_readyDir(root, model).path, 'tokenizer.json'),
        );
        await derived.writeAsString('{}');
        expect(await store.readyDirectory(model), isNotNull);
        await derived.delete();

        final ready = _readyDir(root, model);
        await ready.delete(recursive: true);
        expect(await store.readyDirectory(model), isNull);

        await File(ready.path).writeAsString('not a directory');
        expect(await store.readyDirectory(model), isNull);
        await File(ready.path).delete();

        final outside = await Directory(p.join(root.path, 'outside-target'))
            .create();
        await File(p.join(outside.path, 'keep.txt')).writeAsString('keep');
        await Link(ready.path).create(outside.path);
        expect(await store.readyDirectory(model), isNull);
        expect(await File(p.join(outside.path, 'keep.txt')).exists(), isTrue);
        await Link(ready.path).delete();
      },
    );

    test('readyDirectory rejects invalid model definitions', () async {
      final store = newStore();
      final files = _qwenFiles();
      final validSha = 'a' * 64;
      final badModels = <String, TranscriptionModel>{
        'empty-id': _modelFor(
          id: '',
          files: files,
          sources: const <TranscriptionModelSource>[],
        ),
        'empty-repo': _modelFor(
          files: files,
          repo: '   ',
          sources: const <TranscriptionModelSource>[],
        ),
        'empty-revision': _modelFor(
          files: files,
          revision: '',
          sources: const <TranscriptionModelSource>[],
        ),
        'empty-files': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: const <TranscriptionModelFile>[],
        ),
        'unsafe-path': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: const <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: '../escape',
              bytes: 10,
              sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              required: true,
            ),
          ],
        ),
        'duplicate-path': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 1,
              sha256: validSha,
              required: true,
            ),
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 1,
              sha256: validSha,
              required: true,
            ),
          ],
        ),
        'zero-bytes': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 0,
              sha256: validSha,
              required: true,
            ),
          ],
        ),
        'negative-bytes': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: -1,
              sha256: validSha,
              required: true,
            ),
          ],
        ),
        'uppercase-sha': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 1,
              sha256: 'A' * 64,
              required: true,
            ),
          ],
        ),
        'short-sha': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 1,
              sha256: 'a' * 63,
              required: true,
            ),
          ],
        ),
        'nonhex-sha': _modelFor(
          files: const <String, List<int>>{},
          sources: const <TranscriptionModelSource>[],
          pinnedFiles: <TranscriptionModelFile>[
            TranscriptionModelFile(
              path: 'config.json',
              bytes: 1,
              sha256: 'g' * 64,
              required: true,
            ),
          ],
        ),
      };
      for (final entry in badModels.entries) {
        expect(
          await store.readyDirectory(entry.value),
          isNull,
          reason: entry.key,
        );
      }
    });

    test(
      'refresh detects byte mismatch, missing file and corrupt manifest',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(model);
        final configFile = _contentFile(root, model, 'config.json');
        final original = await configFile.readAsBytes();
        final manifestFile = _manifestPath(root, model);
        final validManifest = await manifestFile.readAsString();

        await configFile.writeAsBytes(<int>[...original, 0]);
        expect(await store.readyDirectory(model), isNull);
        await store.refresh();
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _readyDir(root, model).exists(), isTrue);

        await configFile.writeAsBytes(original);
        await store.refresh();
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);

        await configFile.delete();
        await store.refresh();
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _readyDir(root, model).exists(), isTrue);

        await configFile.writeAsBytes(original);
        await store.refresh();
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);

        await manifestFile.writeAsString('{bad json');
        expect(await store.readManifest(model.id), isNull);
        expect(await store.readyDirectory(model), isNull);
        await store.refresh();
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _readyDir(root, model).exists(), isTrue);

        await manifestFile.writeAsString(validManifest);
        await store.refresh();
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      },
    );
  });

  group('staging layout and Range resume', () {
    test(
      'resumes staged .part with Range 206 and Content-Range verification',
      () async {
        final weights = _payload(6000, seed: 2);
        final files = _qwenFiles(weights: weights);
        final prefixLength = 1500;
        const runId = 'run-resume-1';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
        final weightsRequest = server.requests.singleWhere(
          (request) => request.path == '/model.safetensors',
        );
        expect(weightsRequest.range, 'bytes=$prefixLength-');
        final otherRequests = server.requests.where(
          (request) => request.path != '/model.safetensors',
        );
        expect(otherRequests, hasLength(files.length - 1));
        for (final request in otherRequests) {
          expect(request.range, isNull, reason: request.path);
        }
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _readyDir(root, model).exists(), isTrue);
      },
    );

    test(
      'resumes a nested relative path .part under deterministic .staging',
      () async {
        final weights = _payload(1536, seed: 5);
        final files = _nestedWhisperFiles(weights: weights);
        const relativePath = 'nested/tokenizer.json';
        final nestedBytes = files[relativePath]!;
        final prefixLength = nestedBytes.length - 1;
        const runId = 'run-nested-resume';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'nested-resume',
          family: 'whisper',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          relativePath,
          nestedBytes.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          await _contentFile(root, model, relativePath).readAsBytes(),
          nestedBytes,
        );
        final nestedRequest = server.requests.singleWhere(
          (request) => request.path == '/$relativePath',
        );
        expect(nestedRequest.range, 'bytes=$prefixLength-');
        expect(await _stagingRoot(root, model).exists(), isFalse);
      },
    );

    test(
      'full staged .part with matching SHA is reused without network',
      () async {
        final weights = _payload(3000, seed: 2);
        final files = _qwenFiles(weights: weights);
        const runId = 'run-full-part';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights,
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          server.requests.where((r) => r.path == '/model.safetensors'),
          isEmpty,
        );
        expect(server.requests, hasLength(files.length - 1));
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test('refresh reports deterministic staged bytes and keeps verified staged files', () async {
      final weights = _payload(3000, seed: 7);
      final files = _qwenFiles(weights: weights);
      const prefixLength = 1200;
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'refresh-staged-model',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _writeStagedPart(
        root,
        model,
        '',
        'model.safetensors',
        weights.sublist(0, prefixLength),
      );
      await _writeStagedFile(
        root,
        model,
        '',
        'config.json',
        files['config.json']!,
      );
      final store = newStore();
      store.stateOf(model);
      await store.refresh();
      final refreshed = store.stateFor(model.id);
      expect(refreshed.status, TranscriptionModelStatus.notDownloaded);
      expect(
        refreshed.downloadedBytes,
        prefixLength + files['config.json']!.length,
      );
      expect(await _stagingRoot(root, model).exists(), isTrue);

      await store.download(model);

      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      final weightsRequest = server.requests.singleWhere(
        (r) => r.path == '/model.safetensors',
      );
      expect(weightsRequest.range, 'bytes=$prefixLength-');
      expect(server.requests.where((r) => r.path == '/config.json'), isEmpty);
    });

    test('transient HTTP 503 retries per file with bounded attempts and then succeeds', () async {
      final files = _qwenFiles();
      var weightsAttempts = 0;
      final server = await startServer((request, _) async {
        if (request.uri.path == '/model.safetensors') {
          weightsAttempts++;
          if (weightsAttempts <= 2) {
            await _respond(request, utf8.encode('temporary'), status: 503);
            return;
          }
        }
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'retry-transient-model',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(
        fileRetryBaseDelay: const Duration(milliseconds: 1),
      );

      await store.download(model);

      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(weightsAttempts, 3);
      expect(
        await _contentFile(root, model, 'model.safetensors').readAsBytes(),
        files['model.safetensors'],
      );
    });

    test(
      'sizeMismatch removes the oversized partial and preserves verified staged files',
      () async {
        final files = _qwenFiles();
        final model = _modelFor(
          id: 'size-mismatch-model',
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: 'http://127.0.0.1:1'),
          ],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        final store = newStore(
          httpClientFactory: () => _OversizedWeightsHttpClient(files),
        );

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.sizeMismatch);
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(
          state.downloadedBytes,
          greaterThanOrEqualTo(files['config.json']!.length),
        );
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test(
      'valid staged files are reused and stale staged files are replaced',
      () async {
        final files = _qwenFiles();
        const runId = 'run-staged-files';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          runId,
          'model.safetensors',
          files['model.safetensors']!,
        );
        final originalConfig = files['config.json']!;
        final staleConfig = List<int>.of(originalConfig);
        final marker = utf8.encode('qwen3_asr');
        final replacement = utf8.encode('qwen3_asx');
        final markerIndex = _indexOfBytes(originalConfig, marker);
        expect(markerIndex, greaterThanOrEqualTo(0));
        staleConfig.setRange(
          markerIndex,
          markerIndex + replacement.length,
          replacement,
        );
        expect(staleConfig, hasLength(originalConfig.length));
        await _writeStagedFile(root, model, runId, 'config.json', staleConfig);
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          server.requests.where((r) => r.path == '/model.safetensors'),
          isEmpty,
        );
        expect(
          server.requests.where((r) => r.path == '/config.json'),
          hasLength(1),
        );
        expect(
          await _contentFile(root, model, 'config.json').readAsBytes(),
          originalConfig,
        );
      },
    );

    test(
      '206 Content-Length must equal remaining bytes and preserve verified staged files',
      () async {
        final weights = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 1000;
        const runId = 'run-206-length';
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            final remaining = weights.sublist(prefixLength);
            await _respond(
              request,
              remaining.sublist(0, remaining.length - 1),
              status: 206,
              contentRange:
                  'bytes $prefixLength-${weights.length - 1}/${weights.length}',
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, 'http-status-206');
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(
          state.downloadedBytes,
          greaterThanOrEqualTo(files['config.json']!.length),
        );
        final weightReqs = server.requests
            .where((r) => r.path == '/model.safetensors')
            .toList();
        expect(weightReqs, hasLength(2));
        expect(weightReqs[0].range, 'bytes=$prefixLength-');
        expect(weightReqs[1].range, isNull);
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test(
      '206 Content-Range start mismatch fails closed and preserves verified staged files',
      () async {
        final weights = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 1000;
        const runId = 'run-206-range';
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            final remaining = weights.sublist(prefixLength);
            await _respond(
              request,
              remaining,
              status: 206,
              contentRange: 'bytes 0-${weights.length - 1}/${weights.length}',
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, 'http-status-206');
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        final weightReqs = server.requests
            .where((r) => r.path == '/model.safetensors')
            .toList();
        expect(weightReqs, hasLength(2));
        expect(weightReqs[0].range, 'bytes=$prefixLength-');
        expect(weightReqs[1].range, isNull);
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test(
      '206 without Content-Range fails closed and preserves verified staged files',
      () async {
        final weights = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 500;
        const runId = 'run-206-no-range';
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            final remaining = weights.sublist(prefixLength);
            await _respond(request, remaining, status: 206);
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, 'http-status-206');
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        final weightReqs = server.requests
            .where((r) => r.path == '/model.safetensors')
            .toList();
        expect(weightReqs, hasLength(2));
        expect(weightReqs[0].range, 'bytes=$prefixLength-');
        expect(weightReqs[1].range, isNull);
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test(
      'unsolicited 206 without Range fails closed and preserves verified staged files',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          final relative = _relativeToPrefix(request.uri.path, '');
          final payload = relative == null ? null : files[relative];
          if (payload == null) {
            await _respond(request, utf8.encode('missing'), status: 404);
            return;
          }
          await _respond(request, payload, status: 206);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, 'http-status-206');
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test(
      '200 Content-Length mismatch removes the affected .part and preserves verified staged files',
      () async {
        final weights = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            await _respond(request, weights.sublist(0, weights.length - 1));
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          '',
          'model.safetensors',
          weights.sublist(0, 32),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(server.requests, isNotEmpty);
        for (final request in server.requests) {
          expect(request.acceptEncoding, 'identity');
        }
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test(
      'chunked 200 without Content-Length rewrites the .part and completes',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            await _respond(
              request,
              files['model.safetensors']!,
              chunked: true,
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          '',
          'model.safetensors',
          files['model.safetensors']!.sublist(0, 32),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.ready);
        expect(state.error, isNull);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          files['model.safetensors'],
        );
        expect(
          await _contentFile(root, model, 'config.json').readAsBytes(),
          files['config.json'],
        );
        expect(await _readyDir(root, model).exists(), isTrue);
      },
    );

    test('Range 200 rewrites the .part file from offset zero', () async {
      final weights = _payload(5000, seed: 2);
      final files = _qwenFiles(weights: weights);
      const prefixLength = 1500;
      const runId = 'run-rewrite';
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files, honourRange: false);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final stale = List<int>.filled(prefixLength, 0xAA);
      await _writeStagedPart(root, model, runId, 'model.safetensors', stale);
      final store = newStore();

      await store.download(model);

      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      final weightsRequest = server.requests.singleWhere(
        (r) => r.path == '/model.safetensors',
      );
      expect(weightsRequest.range, 'bytes=$prefixLength-');
      final bytes = await _contentFile(
        root,
        model,
        'model.safetensors',
      ).readAsBytes();
      expect(bytes, weights);
      expect(bytes.length, weights.length);
      expect(await _stagingRoot(root, model).exists(), isFalse);
    });

    test(
      'stale .part longer than the file is discarded before downloading',
      () async {
        final weights = _payload(2048, seed: 2);
        final files = _qwenFiles(weights: weights);
        const runId = 'run-oversized-part';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          List<int>.filled(9000, 0x11),
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        final weightsRequest = server.requests.singleWhere(
          (r) => r.path == '/model.safetensors',
        );
        expect(weightsRequest.range, isNull);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test(
      'non-success HTTP status fails without throwing and cleans staging',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _respond(request, utf8.encode('missing'), status: 404);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}404');
        expect(state.downloadedBytes, 0);
        expect(server.requests, isNotEmpty);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test(
      'network failure fails closed, cleans staging and never throws',
      () async {
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final files = _qwenFiles();
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.custom(url: 'http://127.0.0.1:$deadPort'),
          ],
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.networkFailed);
        expect(state.downloadedBytes, 0);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _readyDir(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test('stalled response body times out as a network failure', () async {
      final files = _qwenFiles();
      final gate = Completer<void>();
      final server = await startServer((request, _) async {
        await _serveGatedDirectory(request, files, gate, firstChunk: 128);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(bodyIdleTimeout: const Duration(milliseconds: 80));

      await store.download(model).timeout(const Duration(seconds: 5));
      if (!gate.isCompleted) gate.complete();

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.networkFailed);
      expect(state.downloadedBytes, greaterThan(0));
      expect(await _stagingRoot(root, model).exists(), isTrue);
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isTrue,
      );
      expect(await _readyDir(root, model).exists(), isFalse);
    });

    test('stalled response headers time out as a network failure', () async {
      final files = _qwenFiles();
      final gate = Completer<void>();
      final requestSeen = Completer<void>();
      final server = await startServer((request, _) async {
        if (!requestSeen.isCompleted) requestSeen.complete();
        await gate.future;
        try {
          await _serveDirectory(request, files);
        } catch (_) {}
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(
        responseHeaderTimeout: const Duration(milliseconds: 80),
      );
      final sw = Stopwatch()..start();
      await store.download(model).timeout(const Duration(seconds: 5));
      sw.stop();
      if (!gate.isCompleted) gate.complete();

      final state = store.stateFor(model.id);
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.networkFailed);
      expect(state.downloadedBytes, 0);
      expect(await _stagingRoot(root, model).exists(), isFalse);
      expect(await _readyDir(root, model).exists(), isFalse);
    });
  });

  group('structural validation', () {
    test(
      'malformed or unsupported config.json fails with invalid-model-dir',
      () async {
        final cases = <String, List<int>>{
          'malformed-json': utf8.encode('{not json'),
          'json-array': utf8.encode('[]'),
          'missing-model-type': utf8.encode(jsonEncode(<String, Object?>{})),
          'non-string-model-type': utf8.encode(
            jsonEncode(<String, Object?>{'model_type': 5}),
          ),
          'unknown-model-type': utf8.encode(
            jsonEncode(<String, Object?>{'model_type': 'llama'}),
          ),
          'removed-glm-type': utf8.encode(
            jsonEncode(<String, Object?>{'model_type': 'glmasr'}),
          ),
          'removed-cohere-type': utf8.encode(
            jsonEncode(<String, Object?>{'model_type': 'cohere_asr_v2'}),
          ),
        };
        for (final entry in cases.entries) {
          final files = _qwenFiles();
          files['config.json'] = entry.value;
          await expectStructuralFailure(
            files: files,
            expectedError: TranscriptionModelErrors.invalidModelDir,
          );
        }
      },
    );

    test('config model_type must match the catalog family', () async {
      final files = _qwenFiles();
      files['config.json'] = utf8.encode(
        jsonEncode(<String, Object?>{'model_type': 'whisper'}),
      );
      await expectStructuralFailure(
        files: files,
        expectedError: TranscriptionModelErrors.invalidModelDir,
      );
    });

    test('invalid weight index fails with invalid-model-dir', () async {
      final indexPayloads = <String, List<int>>{
        'malformed-json': utf8.encode('not-json'),
        'json-array': utf8.encode('[]'),
        'missing-weight-map': utf8.encode(jsonEncode(<String, Object?>{})),
        'empty-weight-map': utf8.encode(
          jsonEncode(<String, Object?>{'weight_map': <String, Object?>{}}),
        ),
        'non-string-weight': utf8.encode(
          jsonEncode(<String, Object?>{
            'weight_map': <String, Object?>{'w': 5},
          }),
        ),
        'empty-weight-path': utf8.encode(
          jsonEncode(<String, Object?>{
            'weight_map': <String, Object?>{'w': ''},
          }),
        ),
        'unsafe-weight-path': utf8.encode(
          jsonEncode(<String, Object?>{
            'weight_map': <String, Object?>{'w': '../escape'},
          }),
        ),
      };
      for (final entry in indexPayloads.entries) {
        final files = _qwenFiles();
        files['model.safetensors.index.json'] = entry.value;
        await expectStructuralFailure(
          files: files,
          expectedError: TranscriptionModelErrors.invalidModelDir,
        );
      }
    });

    test('missing files fail with missing-file and clean staging', () async {
      final indexFiles = _qwenFiles();
      indexFiles['model.safetensors.index.json'] = utf8.encode(
        jsonEncode(<String, Object?>{
          'weight_map': <String, Object?>{'w': 'shard-0001.safetensors'},
        }),
      );
      await expectStructuralFailure(
        files: indexFiles,
        expectedError: TranscriptionModelErrors.missingFile,
      );

      final noWeights = _qwenFiles()..remove('model.safetensors');
      await expectStructuralFailure(
        files: noWeights,
        expectedError: TranscriptionModelErrors.missingFile,
      );

      final noVocab = _qwenFiles()..remove('vocab.json');
      await expectStructuralFailure(
        files: noVocab,
        expectedError: TranscriptionModelErrors.missingFile,
      );

      final noTokenizerConfig = _qwenFiles()
        ..remove('tokenizer_config.json');
      await expectStructuralFailure(
        files: noTokenizerConfig,
        expectedError: TranscriptionModelErrors.missingFile,
      );

      final whisperNoSpecial = _whisperFiles()
        ..remove('special_tokens_map.json');
      await expectStructuralFailure(
        files: whisperNoSpecial,
        family: 'whisper',
        expectedError: TranscriptionModelErrors.missingFile,
      );
    });

    test(
      'readyDirectory rejects a symlinked content file inside model/',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'symlink-content-model',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        store.stateOf(model);
        await store.download(model);
        expect(await store.readyDirectory(model), isNotNull);

        final content = _contentFile(root, model, 'vocab.json');
        final outside = File(p.join(root.path, 'outside-vocab.json'));
        await content.rename(outside.path);
        await Link(content.path).create(outside.path);

        expect(await store.readyDirectory(model), isNull);
        await store.refresh();
        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _readyDir(root, model).exists(), isTrue);
      },
    );

    test(
      'GGUF magic is not checked and valid safetensors bytes are accepted',
      () async {
        final weights = _payload(2048, seed: 6);
        weights[0] = 0x47;
        weights[1] = 0x47;
        weights[2] = 0x55;
        weights[3] = 0x46;
        final files = _qwenFiles(weights: weights);
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );
  });

  group('integrity, disk preflight and failure cleanup', () {
    test(
      'checksum mismatch removes the corrupt .part and preserves verified staged files',
      () async {
        final weights = _payload(4096, seed: 1);
        final served = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        final servedFiles = _qwenFiles(weights: served);
        final server = await startServer((request, _) async {
          await _serveDirectory(request, servedFiles);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.checksumMismatch);
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(
          state.downloadedBytes,
          greaterThanOrEqualTo(files['config.json']!.length),
        );
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(
          await _stagingStagedFile(
            root,
            model,
            '',
            'model.safetensors',
          ).exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isFalse);
      },
    );

    test(
      'checksum mismatch with a resumed .part discards the partial and preserves verified staged files',
      () async {
        final weights = _payload(4096, seed: 1);
        final served = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        final servedFiles = _qwenFiles(weights: served);
        const prefixLength = 1000;
        const runId = 'run-bad-sha-resume';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, servedFiles);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedFile(
          root,
          model,
          '',
          'config.json',
          files['config.json']!,
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.checksumMismatch);
        expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
        expect(
          server.requests
              .singleWhere((r) => r.path == '/model.safetensors')
              .range,
          'bytes=$prefixLength-',
        );
        expect(
          await _stagingStagedFile(root, model, '', 'config.json').exists(),
          isTrue,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
        );
        expect(await _stagingRoot(root, model).exists(), isTrue);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test('disk preflight rejects below ceil(remaining bytes * 1.2) without requesting', () async {
      final weights = _payload(4096, seed: 2);
      final files = _qwenFiles(weights: weights);
      const prefixLength = 300;
      const runId = 'run-disk-low';
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _writeStagedPart(
        root,
        model,
        runId,
        'model.safetensors',
        weights.sublist(0, prefixLength),
      );
      final remaining = model.bytes - prefixLength;
      final platform = _FakePlatform()
        ..diskBytes =
            TranscriptionModelStore.requiredDiskBytesFor(remaining) - 1;
      final store = newStore(platform: platform);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.insufficientDiskSpace);
      expect(state.downloadedBytes, prefixLength);
      expect(server.requests, isEmpty);
      expect(platform.diskCalls, 1);
      expect(platform.lastDiskPath, p.join(root.path, model.id));
      final part = _stagingPartFile(root, model, runId, 'model.safetensors');
      expect(await part.exists(), isTrue);
      expect(await part.length(), prefixLength);
      expect(await _readyDir(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);
    });

    test(
      'disk preflight accepts exactly ceil(remaining bytes * 1.2) and resumes',
      () async {
        final weights = _payload(4096, seed: 2);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 300;
        const runId = 'run-disk-exact';
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          runId,
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final remaining = model.bytes - prefixLength;
        final platform = _FakePlatform()
          ..diskBytes = TranscriptionModelStore.requiredDiskBytesFor(remaining);
        final store = newStore(platform: platform);

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(
          server.requests
              .singleWhere((r) => r.path == '/model.safetensors')
              .range,
          'bytes=$prefixLength-',
        );
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test(
      'disk preflight accepts exactly ceil(bytes * 1.2) with no staged bytes',
      () async {
        final weights = _payload(1000, seed: 2);
        final files = _qwenFiles(weights: weights);
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final required = TranscriptionModelStore.requiredDiskBytesFor(
          model.bytes,
        );
        final platform = _FakePlatform()..diskBytes = required;
        final store = newStore(platform: platform);

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests, hasLength(files.length));
      },
    );

    test('disk preflight platform failure fails closed', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final platform = _FakePlatform()..diskError = StateError('no disk info');
      final store = newStore(platform: platform);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.diskCheckFailed);
      expect(state.downloadedBytes, 0);
      expect(server.requests, isEmpty);
      expect(await _readyDir(root, model).exists(), isFalse);
    });

    test(
      'invalid model definitions fail without touching the network',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final store = newStore();
        final badModels = <String, TranscriptionModel>{
          'bad-sha': _modelFor(
            id: 'bad-sha',
            files: files,
            sources: <TranscriptionModelSource>[_customSource(server)],
            pinnedFiles: <TranscriptionModelFile>[
              TranscriptionModelFile(
                path: 'config.json',
                bytes: 1,
                sha256: 'not-a-sha',
                required: true,
              ),
            ],
          ),
          'unsafe-file-path': _modelFor(
            id: 'unsafe-path',
            files: files,
            sources: <TranscriptionModelSource>[_customSource(server)],
            pinnedFiles: <TranscriptionModelFile>[
              TranscriptionModelFile(
                path: '../escape',
                bytes: 1,
                sha256: 'a' * 64,
                required: true,
              ),
            ],
          ),
          'duplicate-file-path': _modelFor(
            id: 'duplicate-path',
            files: files,
            sources: <TranscriptionModelSource>[_customSource(server)],
            pinnedFiles: <TranscriptionModelFile>[
              TranscriptionModelFile(
                path: 'config.json',
                bytes: 1,
                sha256: 'a' * 64,
                required: true,
              ),
              TranscriptionModelFile(
                path: 'config.json',
                bytes: 1,
                sha256: 'a' * 64,
                required: true,
              ),
            ],
          ),
          'empty-files': _modelFor(
            id: 'empty-files',
            files: const <String, List<int>>{},
            sources: <TranscriptionModelSource>[_customSource(server)],
            pinnedFiles: const <TranscriptionModelFile>[],
          ),
          'empty-repo': _modelFor(
            id: 'empty-repo',
            files: files,
            repo: '',
            sources: <TranscriptionModelSource>[_customSource(server)],
          ),
          'empty-revision': _modelFor(
            id: 'empty-revision',
            files: files,
            revision: '',
            sources: <TranscriptionModelSource>[_customSource(server)],
          ),
        };
        for (final entry in badModels.entries) {
          await store.download(entry.value);
          final state = store.stateFor(entry.value.id);
          expect(
            state.status,
            TranscriptionModelStatus.failed,
            reason: entry.key,
          );
          expect(
            state.error,
            TranscriptionModelErrors.invalidModel,
            reason: entry.key,
          );
          expect(
            await _readyDir(root, entry.value).exists(),
            isFalse,
            reason: entry.key,
          );
        }
        expect(server.requests, isEmpty);
      },
    );
  });

  group('atomic commit and .trash rollback', () {
    test(
      'reinstall over an existing model replaces it and deletes .trash',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _seedExistingModel(root, model, marker: 'old-upgrade-bytes');
        final store = newStore(now: () => DateTime.utc(2026, 12, 22, 12));

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        final ready = _readyDir(root, model);
        expect(await ready.exists(), isTrue);
        expect(
          await File(p.join(ready.path, 'old-marker.bin')).exists(),
          isFalse,
        );
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
            reason: entry.key,
          );
        }
        final manifest = await store.readManifest(model.id);
        expect(manifest?['revision'], model.revision);
        expect(manifest?['bytes'], model.bytes);
        expect(await _trashRoot(root, model).exists(), isFalse);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _manifestTempPath(root, model).exists(), isFalse);
      },
    );

    test(
      'failed manifest rename rolls back .trash and restores the old model',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final ready = _readyDir(root, model);
        await ready.create(recursive: true);
        await File(p.join(ready.path, 'config.json')).writeAsString(
          jsonEncode(<String, Object?>{'model_type': 'qwen3_asr'}),
        );
        final oldMarker = utf8.encode('rollback-old-model');
        await File(p.join(ready.path, 'old-marker.bin'))
            .writeAsBytes(oldMarker, flush: true);
        final manifestDir = Directory(_manifestPath(root, model).path);
        await manifestDir.create(recursive: true);
        await File(p.join(manifestDir.path, 'keep.txt'))
            .writeAsString('keep', flush: true);
        final store = newStore(now: () => DateTime.utc(2026, 12, 22, 12));

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, TranscriptionModelErrors.manifestWriteFailed);
        expect(state.downloadedBytes, 0);
        expect(await ready.exists(), isTrue);
        expect(
          await File(p.join(ready.path, 'old-marker.bin')).readAsBytes(),
          oldMarker,
        );
        for (final path in files.keys) {
          if (path == 'config.json') continue;
          expect(
            await _contentFile(root, model, path).exists(),
            isFalse,
            reason: path,
          );
        }
        expect(await manifestDir.exists(), isTrue);
        expect(
          await File(p.join(manifestDir.path, 'keep.txt')).readAsString(),
          'keep',
        );
        expect(await _trashRoot(root, model).exists(), isFalse);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _manifestTempPath(root, model).exists(), isFalse);
      },
    );

    test(
      'commit replaces a symlinked model path without touching its target',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _modelRoot(root, model).create(recursive: true);
        final outside = await Directory(
          p.join(root.path, 'outside-link-target'),
        ).create();
        await File(p.join(outside.path, 'keep.txt')).writeAsString('keep');
        final ready = _readyDir(root, model);
        await Link(ready.path).create(outside.path);
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        final type = await FileSystemEntity.type(
          ready.path,
          followLinks: false,
        );
        expect(type, FileSystemEntityType.directory);
        expect(await File(p.join(outside.path, 'keep.txt')).exists(), isTrue);
        expect(
          await File(p.join(outside.path, 'keep.txt')).readAsString(),
          'keep',
        );
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
          );
        }
      },
    );

    test('old model is preserved on checksum failure', () async {
      final expected = _payload(2048, seed: 1);
      final served = _payload(2048, seed: 2);
      final files = _qwenFiles(weights: expected);
      final servedFiles = _qwenFiles(weights: served);
      final server = await startServer((request, _) async {
        await _serveDirectory(request, servedFiles);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _seedExistingModel(root, model, marker: 'preserved-old');
      await _writeStagedFile(
        root,
        model,
        '',
        'config.json',
        files['config.json']!,
      );
      final oldManifest = await _manifestPath(root, model).readAsString();
      final store = newStore();

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.checksumMismatch);
      expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
      expect(
        state.downloadedBytes,
        greaterThanOrEqualTo(files['config.json']!.length),
      );
      expect(await _readyDir(root, model).exists(), isTrue);
      expect(
        await File(p.join(_readyDir(root, model).path, 'old-marker.bin'))
            .readAsString(),
        'preserved-old',
      );
      expect(await _manifestPath(root, model).readAsString(), oldManifest);
      expect(
        await _stagingStagedFile(root, model, '', 'config.json').exists(),
        isTrue,
      );
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isFalse,
      );
      expect(await _stagingRoot(root, model).exists(), isTrue);
      expect(await _trashRoot(root, model).exists(), isFalse);
    });

    test('old model is preserved on disk preflight failure', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _seedExistingModel(root, model, marker: 'preserved-disk');
      final oldManifest = await _manifestPath(root, model).readAsString();
      final platform = _FakePlatform()..diskBytes = 0;
      final store = newStore(platform: platform);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.insufficientDiskSpace);
      expect(server.requests, isEmpty);
      expect(await _readyDir(root, model).exists(), isTrue);
      expect(
        await File(p.join(_readyDir(root, model).path, 'old-marker.bin'))
            .readAsString(),
        'preserved-disk',
      );
      expect(await _manifestPath(root, model).readAsString(), oldManifest);
      expect(await _stagingRoot(root, model).exists(), isFalse);
    });
  });

  group('cancel, concurrency and cleanup', () {
    test('cancel mid-download preserves deterministic staging for cross-run resume', () async {
      final files = _qwenFiles(weights: _payload(6000, seed: 2));
      final gate = Completer<void>();
      var gated = true;
      final server = await startServer((request, _) async {
        if (!gated) {
          await _serveDirectory(request, files);
          return;
        }
        await _serveGatedDirectory(request, files, gate, firstChunk: 256);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();

      final downloadFuture = store.download(model);
      await _waitForState(
        store,
        model.id,
        (state) =>
            state.status == TranscriptionModelStatus.downloading &&
            state.downloadedBytes > 0,
      );
      final part = _stagingPartFile(root, model, '', 'model.safetensors');
      final partDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (!(await part.exists() && await part.length() > 0)) {
        if (DateTime.now().isAfter(partDeadline)) {
          fail('timed out waiting for deterministic .part file');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await store.cancel(model.id).timeout(const Duration(seconds: 5));
      await downloadFuture.timeout(const Duration(seconds: 5));
      gated = false;
      if (!gate.isCompleted) gate.complete();

      final cancelled = store.stateFor(model.id);
      expect(cancelled.status, TranscriptionModelStatus.notDownloaded);
      expect(cancelled.downloadedBytes, greaterThan(0));
      expect(cancelled.totalBytes, model.bytes);
      expect(cancelled.error, isNull);
      expect(await _stagingRoot(root, model).exists(), isTrue);
      expect(await part.exists(), isTrue);
      final partLength = await part.length();
      expect(partLength, greaterThan(0));
      expect(
        await Directory(p.join(_stagingRoot(root, model).path, 'run-1'))
            .exists(),
        isFalse,
      );
      expect(await _readyDir(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);

      // A fresh store (simulating an app relaunch) reports the staged bytes
      // after refresh, and the next download resumes with Range requests.
      final restarted = newStore();
      restarted.stateOf(model);
      await restarted.refresh();
      expect(
        restarted.stateFor(model.id).status,
        TranscriptionModelStatus.notDownloaded,
      );
      expect(
        restarted.stateFor(model.id).downloadedBytes,
        cancelled.downloadedBytes,
      );

      final requestsBefore = server.requests.length;
      await restarted.download(model);
      expect(
        restarted.stateFor(model.id).status,
        TranscriptionModelStatus.ready,
      );
      expect(server.requests.length, greaterThan(requestsBefore));
      final weightRequest = server.requests
          .skip(requestsBefore)
          .singleWhere((request) => request.path == '/model.safetensors');
      expect(weightRequest.range, 'bytes=$partLength-');
      for (final entry in files.entries) {
        expect(
          await _contentFile(root, model, entry.key).readAsBytes(),
          entry.value,
        );
      }
    });

    test(
      'cancel while waiting for response headers completes promptly',
      () async {
        final files = _qwenFiles();
        final gate = Completer<void>();
        final requestSeen = Completer<void>();
        final server = await startServer((request, _) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          await gate.future;
          try {
            await _serveDirectory(request, files);
          } catch (_) {}
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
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
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test('cancel during verification keeps verified staged files and preserves old model', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _seedExistingModel(root, model, marker: 'preserved-verify');
      final oldManifest = await _manifestPath(root, model).readAsString();
      final store = newStore();
      Future<void>? cancelFuture;
      var cancelRequested = false;
      void listener() {
        if (!cancelRequested &&
            store.stateFor(model.id).status ==
                TranscriptionModelStatus.verifying) {
          cancelRequested = true;
          cancelFuture = store.cancel(model.id);
        }
      }

      store.addListener(listener);
      await store.download(model).timeout(const Duration(seconds: 10));
      store.removeListener(listener);
      expect(cancelRequested, isTrue);
      await cancelFuture?.timeout(const Duration(seconds: 5));

      final cancelled = store.stateFor(model.id);
      expect(cancelled.status, TranscriptionModelStatus.notDownloaded);
      expect(cancelled.downloadedBytes, model.bytes);
      expect(cancelled.error, isNull);
      expect(await _stagingRoot(root, model).exists(), isTrue);
      expect(
        await File(p.join(_readyDir(root, model).path, 'old-marker.bin'))
            .readAsString(),
        'preserved-verify',
      );
      expect(await _manifestPath(root, model).readAsString(), oldManifest);

      final requestsBefore = server.requests.length;
      await store.download(model);
      expect(server.requests.length, requestsBefore);
      expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
      expect(
        await File(p.join(_readyDir(root, model).path, 'old-marker.bin'))
            .exists(),
        isFalse,
      );
    });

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
        final files = _qwenFiles();
        final gate = Completer<void>();
        final requestSeen = Completer<void>();
        final server = await startServer((request, _) async {
          if (!requestSeen.isCompleted) requestSeen.complete();
          await gate.future;
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        final first = store.download(model);
        await requestSeen.future.timeout(const Duration(seconds: 5));
        final second = store.download(model);
        expect(identical(first, second), isTrue);

        gate.complete();
        await Future.wait(<Future<void>>[first, second])
            .timeout(const Duration(seconds: 10));

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests, hasLength(files.length));
      },
    );

    test(
      'deleteModel cancels an active download and removes the directory',
      () async {
        final files = _qwenFiles(weights: _payload(6000, seed: 2));
        final gate = Completer<void>();
        final server = await startServer((request, _) async {
          await _serveGatedDirectory(request, files, gate, firstChunk: 256);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        final downloadFuture = store.download(model);
        await _waitForState(
          store,
          model.id,
          (state) =>
              state.status == TranscriptionModelStatus.downloading &&
              state.downloadedBytes > 0,
        );

        await store.deleteModel(model.id).timeout(const Duration(seconds: 5));
        await downloadFuture.timeout(const Duration(seconds: 5));
        if (!gate.isCompleted) gate.complete();

        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _modelRoot(root, model).exists(), isFalse);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );
  });

  group('redirects, chunked and content-encoding', () {
    test(
      'Hugging Face 307 redirect preserves Accept-Encoding: identity on every hop',
      () async {
        final files = _qwenFiles();
        late _TestServer server;
        server = await startServer((request, _) async {
          final path = request.uri.path;
          final resolvePrefix = '/test/repo/resolve/$_testRevision/';
          if (path.startsWith(resolvePrefix)) {
            final relative = path.substring(resolvePrefix.length);
            await _respondRedirect(
              request,
              HttpStatus.temporaryRedirect,
              server.url('/api/resolve-cache/$relative'),
              body: utf8.encode('redirect body'),
            );
            return;
          }
          const cachePrefix = '/api/resolve-cache/';
          if (path.startsWith(cachePrefix)) {
            final relative = path.substring(cachePrefix.length);
            final body = files[relative];
            if (body == null) {
              await _respond(request, utf8.encode('missing'), status: 404);
              return;
            }
            if (request.headers.value(HttpHeaders.acceptEncodingHeader) !=
                'identity') {
              await _respond(
                request,
                gzip.encode(body),
                contentEncoding: 'gzip',
                chunked: true,
              );
              return;
            }
            await _respond(request, body);
            return;
          }
          await _respond(request, utf8.encode('missing'), status: 404);
        });
        final model = _modelFor(
          id: 'hf-307-redirect-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_hfSource(server)],
        );
        final store = newStore();

        await store.download(model);

        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.ready,
          reason: 'redirected HF files must download and verify',
        );
        expect(
          server.requests.every((r) => r.acceptEncoding == 'identity'),
          isTrue,
          reason:
              'every hop must carry identity: '
              '${server.requests.map((r) => '${r.path}:${r.acceptEncoding}').toList()}',
        );
        final targetHops = server.requests
            .where((r) => r.path.startsWith('/api/resolve-cache/'))
            .toList();
        expect(targetHops, hasLength(files.length));
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
            reason: '${entry.key} bytes match',
          );
        }
      },
    );

    test(
      '302 redirect with resume preserves Range and accepts 206 Partial Content',
      () async {
        final weights = _payload(4096, seed: 6);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 1000;
        final server = await startServer((request, _) async {
          if (request.uri.path ==
              '/test/repo/resolve/$_testRevision/model.safetensors') {
            await _respondRedirect(
              request,
              HttpStatus.found,
              '/cdn/model.safetensors',
            );
            return;
          }
          if (request.uri.path == '/cdn/model.safetensors') {
            if (request.headers.value(HttpHeaders.rangeHeader) !=
                'bytes=$prefixLength-') {
              await _respond(
                request,
                utf8.encode('missing range'),
                status: HttpStatus.requestedRangeNotSatisfiable,
              );
              return;
            }
            await _servePayload(request, weights);
            return;
          }
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          id: 'resume-redirect-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_hfSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          '',
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        expect(
          store.stateFor(model.id).status,
          TranscriptionModelStatus.ready,
        );
        final sourceHop = server.requests.singleWhere(
          (r) =>
              r.path ==
              '/test/repo/resolve/$_testRevision/model.safetensors',
        );
        expect(sourceHop.range, 'bytes=$prefixLength-');
        expect(sourceHop.acceptEncoding, 'identity');
        final redirected = server.requests.singleWhere(
          (r) => r.path == '/cdn/model.safetensors',
        );
        expect(redirected.range, 'bytes=$prefixLength-');
        expect(redirected.acceptEncoding, 'identity');
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test('rejects redirects with missing or non-http Location', () async {
      final files = <String, List<int>>{
        'config.json': utf8.encode('{"model_type":"qwen3_asr"}'),
      };
      final cases = <(String, String?)>[
        ('missing', null),
        ('non-http', 'ftp://example.test/config.json'),
      ];
      for (final entry in cases) {
        final server = await startServer((request, _) async {
          if (entry.$2 == null) {
            await _respond(request, const <int>[], status: HttpStatus.found);
          } else {
            await _respondRedirect(
              request,
              HttpStatus.found,
              entry.$2!,
            );
          }
        });
        final model = _modelFor(
          id: 'bad-redirect-${entry.$1}-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore(fileRetryBaseDelay: Duration.zero);

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(
          state.status,
          TranscriptionModelStatus.failed,
          reason: entry.$1,
        );
        expect(
          state.error,
          TranscriptionModelErrors.invalidSource,
          reason: entry.$1,
        );
        expect(server.requests, hasLength(1), reason: entry.$1);
      }
    });

    test('rejects redirects containing userinfo', () async {
      final files = <String, List<int>>{
        'config.json': utf8.encode('{"model_type":"qwen3_asr"}'),
      };
      late _TestServer server;
      server = await startServer((request, _) async {
        await _respondRedirect(
          request,
          HttpStatus.found,
          'http://user:secret@127.0.0.1:${server.port}/secret/config.json',
        );
      });
      final model = _modelFor(
        id: 'userinfo-redirect-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(fileRetryBaseDelay: Duration.zero);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.invalidSource);
      expect(server.requests, hasLength(1));
      expect(server.requests.single.path, '/config.json');
    });

    test('rejects https to http redirect downgrade', () async {
      final files = <String, List<int>>{
        'config.json': utf8.encode('{"model_type":"qwen3_asr"}'),
      };
      final client = _ScriptedHttpClient(<_FakeResponse>[
        _fakeRedirectResponse(
          HttpStatus.found,
          'http://127.0.0.1:1/config.json',
        ),
      ]);
      final model = _modelFor(
        id: 'downgrade-redirect-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[
          const TranscriptionModelSource.custom(
            url: 'https://example.test',
          ),
        ],
      );
      final store = newStore(
        httpClientFactory: () => client,
        fileRetryBaseDelay: Duration.zero,
      );

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.invalidSource);
      expect(client.requested, <Uri>[
        Uri.parse('https://example.test/config.json'),
      ]);
    });

    test('rejects redirect loops beyond five hops', () async {
      final files = <String, List<int>>{
        'config.json': utf8.encode('{"model_type":"qwen3_asr"}'),
      };
      final server = await startServer((request, _) async {
        await _respondRedirect(request, HttpStatus.found, '/loop');
      });
      final model = _modelFor(
        id: 'redirect-loop-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(fileRetryBaseDelay: Duration.zero);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.invalidSource);
      expect(server.requests, hasLength(6));
      expect(server.requests.first.path, '/config.json');
      expect(server.requests.skip(1).every((r) => r.path == '/loop'), isTrue);
    });

    test('truncated or oversized chunked 200 fails with sizeMismatch', () async {
      final weights = _payload(2048, seed: 13);
      final files = _qwenFiles(weights: weights);
      final cases = <String, List<int>>{
        'truncated': weights.sublist(0, weights.length - 1),
        'oversized': <int>[...weights, 0xAA],
      };
      for (final entry in cases.entries) {
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            await _respond(request, entry.value, chunked: true);
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'chunked-${entry.key}-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore(fileRetryBaseDelay: Duration.zero);

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(
          state.status,
          TranscriptionModelStatus.failed,
          reason: entry.key,
        );
        expect(
          state.error,
          TranscriptionModelErrors.sizeMismatch,
          reason: entry.key,
        );
        expect(
          await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
          isFalse,
          reason: entry.key,
        );
        expect(
          await _readyDir(root, model).exists(),
          isFalse,
          reason: entry.key,
        );
        expect(
          await _manifestPath(root, model).exists(),
          isFalse,
          reason: entry.key,
        );
      }
    });

    test('gzip 200 response decompresses exact pinned bytes', () async {
      final weights = _payload(4096, seed: 14);
      final files = _qwenFiles(weights: weights);
      final server = await startServer((request, _) async {
        if (request.uri.path == '/model.safetensors') {
          await _respond(
            request,
            gzip.encode(weights),
            contentEncoding: 'gzip',
            chunked: true,
          );
          return;
        }
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'gzip-200-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.ready);
      expect(
        await _contentFile(root, model, 'model.safetensors').readAsBytes(),
        weights,
      );
      final weightRequest = server.requests.singleWhere(
        (r) => r.path == '/model.safetensors',
      );
      expect(weightRequest.acceptEncoding, 'identity');
    });

    test('gzip 200 oversized zip-bomb fails with sizeMismatch', () async {
      final weights = _payload(2048, seed: 15);
      final files = _qwenFiles(weights: weights);
      final bomb = <int>[...weights, ...List<int>.filled(256 * 1024, 0x41)];
      final server = await startServer((request, _) async {
        if (request.uri.path == '/model.safetensors') {
          await _respond(
            request,
            gzip.encode(bomb),
            contentEncoding: 'gzip',
          );
          return;
        }
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'gzip-bomb-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore(fileRetryBaseDelay: Duration.zero);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.sizeMismatch);
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isFalse,
      );
      expect(await _readyDir(root, model).exists(), isFalse);
    });

    test('malformed gzip and unsupported Content-Encoding fail cleanly', () async {
      final weights = _payload(2048, seed: 16);
      final files = _qwenFiles(weights: weights);
      final cases = <(String, List<int>, String, String)>[
        (
          'malformed-gzip',
          utf8.encode('not gzip'),
          'gzip',
          TranscriptionModelErrors.networkFailed,
        ),
        (
          'unsupported-br',
          gzip.encode(weights),
          'br',
          TranscriptionModelErrors.contentLengthMismatch,
        ),
      ];
      for (final entry in cases) {
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors') {
            await _respond(
              request,
              entry.$2,
              contentEncoding: entry.$3,
              chunked: true,
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'encoding-${entry.$1}-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore(fileRetryBaseDelay: Duration.zero);

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(
          state.status,
          TranscriptionModelStatus.failed,
          reason: entry.$1,
        );
        expect(state.error, entry.$4, reason: entry.$1);
        expect(await _readyDir(root, model).exists(), isFalse, reason: entry.$1);
      }
    });

    test('206 resume rejects gzip Content-Encoding', () async {
      final weights = _payload(4096, seed: 17);
      final files = _qwenFiles(weights: weights);
      const prefixLength = 1000;
      final server = await startServer((request, _) async {
        if (request.uri.path == '/model.safetensors') {
          final remaining = weights.sublist(prefixLength);
          await _respond(
            request,
            gzip.encode(remaining),
            status: HttpStatus.partialContent,
            contentRange:
                'bytes $prefixLength-${weights.length - 1}/${weights.length}',
            contentEncoding: 'gzip',
            chunked: true,
          );
          return;
        }
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        id: 'gzip-206-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      await _writeStagedPart(
        root,
        model,
        '',
        'model.safetensors',
        weights.sublist(0, prefixLength),
      );
      final store = newStore(fileRetryBaseDelay: Duration.zero);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, 'http-status-206');
      final weightReqs = server.requests
          .where((r) => r.path == '/model.safetensors')
          .toList();
      expect(weightReqs, hasLength(2));
      expect(weightReqs[0].range, 'bytes=$prefixLength-');
      expect(weightReqs[1].range, isNull);
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isFalse,
      );
      expect(await _readyDir(root, model).exists(), isFalse);
    });

    test('cancel while following a redirect aborts the next hop promptly', () async {
      final files = <String, List<int>>{
        'config.json': utf8.encode('{"model_type":"qwen3_asr"}'),
      };
      final gate = Completer<void>();
      final slowSeen = Completer<void>();
      final server = await startServer((request, _) async {
        if (request.uri.path == '/config.json') {
          await _respondRedirect(
            request,
            HttpStatus.found,
            '/slow/config.json',
          );
          return;
        }
        if (request.uri.path == '/slow/config.json') {
          if (!slowSeen.isCompleted) slowSeen.complete();
          await gate.future;
          try {
            await _respond(request, files['config.json']!);
          } catch (_) {}
          return;
        }
        await _respond(request, utf8.encode('missing'), status: 404);
      });
      final model = _modelFor(
        id: 'cancel-redirect-${modelCounter++}',
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      final downloadFuture = store.download(model);
      await slowSeen.future.timeout(const Duration(seconds: 5));

      await store.cancel(model.id).timeout(const Duration(seconds: 5));
      await downloadFuture.timeout(const Duration(seconds: 5));
      if (!gate.isCompleted) gate.complete();

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.notDownloaded);
      expect(state.downloadedBytes, 0);
      expect(state.error, isNull);
      expect(server.requests, hasLength(2));
    });
  });

  group('mirror validation, source kinds and fallback', () {
    test(
      'custom mirror overrides catalog sources and joins each relative path',
      () async {
        final files = _nestedWhisperFiles(weights: _payload(1536, seed: 5));
        final direct = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        const mirrorRoot = '/mirror/models/root';
        final mirror = await startServer((request, _) async {
          await _serveDirectory(request, files, prefix: mirrorRoot);
        });
        final model = _modelFor(
          id: 'mirror-nested',
          family: 'whisper',
          files: files,
          sources: <TranscriptionModelSource>[_hfSource(direct)],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{
            'httpProxy': '127.0.0.1',
            'httpPort': 1080,
          };
        final store = newStore(platform: platform);
        final mirrorUrl = mirror.url(mirrorRoot);

        await store.download(model, mirrorUrl: mirrorUrl);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(direct.requests, isEmpty);
        expect(mirror.requests, hasLength(files.length));
        expect(mirror.requests.map((request) => request.path).toSet(), <String>{
          for (final path in files.keys) '$mirrorRoot/$path',
        });
        expect(platform.proxyCalls, 0);
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
          );
        }
        expect((await store.readManifest(model.id))?['source'], 'mirror');
      },
    );

    test('mirror does not bypass SHA-256 or byte-size verification', () async {
      final expected = _payload(2048, seed: 1);
      final badSameLength = _payload(2048, seed: 9);
      final files = _qwenFiles(weights: expected);
      final badFiles = _qwenFiles(weights: badSameLength);
      final direct = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final badMirror = await startServer((request, _) async {
        await _serveDirectory(request, badFiles, prefix: '/mirror');
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_hfSource(direct)],
      );
      await _writeStagedFile(
        root,
        model,
        '',
        'config.json',
        files['config.json']!,
      );
      final store = newStore();

      await store.download(model, mirrorUrl: badMirror.url('/mirror'));

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.checksumMismatch);
      expect(state.downloadedBytes, await _stagedBytesOnDisk(root, model));
      expect(
        state.downloadedBytes,
        greaterThanOrEqualTo(files['config.json']!.length),
      );
      expect(direct.requests, isEmpty);
      expect(badMirror.requests, isNotEmpty);
      expect(
        await _stagingStagedFile(root, model, '', 'config.json').exists(),
        isTrue,
      );
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isFalse,
      );
      expect(await _stagingRoot(root, model).exists(), isTrue);
      expect(await _readyDir(root, model).exists(), isFalse);
      expect(await _manifestPath(root, model).exists(), isFalse);

      final shortFiles = _qwenFiles(
        weights: expected.sublist(0, expected.length - 1),
      );
      final shortMirror = await startServer((request, _) async {
        await _serveDirectory(request, shortFiles, prefix: '/short');
      });
      await store.download(model, mirrorUrl: shortMirror.url('/short'));
      final shortState = store.stateFor(model.id);
      expect(shortState.status, TranscriptionModelStatus.failed);
      expect(shortState.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(
        shortState.downloadedBytes,
        await _stagedBytesOnDisk(root, model),
      );
      expect(
        await _stagingStagedFile(root, model, '', 'config.json').exists(),
        isTrue,
      );
      expect(
        await _stagingPartFile(root, model, '', 'model.safetensors').exists(),
        isFalse,
      );
      expect(await _readyDir(root, model).exists(), isFalse);
    });

    test('invalid mirror URLs fail closed without any request', () async {
      final files = _qwenFiles();
      final server = await startServer((request, _) async {
        await _serveDirectory(request, files);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_customSource(server)],
      );
      final store = newStore();
      for (final bad in const <String>[
        'ftp://example.com/model',
        'file:///tmp/model',
        '/relative/model',
        'https://',
        'http://',
        'http:///nohost',
        'http://invalid host/model',
        'https://user:pass@example.com/model',
        'https://token@example.com/model',
        'https://example.com/model with space',
      ]) {
        await store.download(model, mirrorUrl: bad);
        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed, reason: bad);
        expect(
          state.error,
          TranscriptionModelErrors.invalidMirrorUrl,
          reason: bad,
        );
        expect(state.downloadedBytes, 0, reason: bad);
        expect(await _readyDir(root, model).exists(), isFalse, reason: bad);
        expect(await _manifestPath(root, model).exists(), isFalse, reason: bad);
        expect(await _stagingRoot(root, model).exists(), isFalse, reason: bad);
      }
      expect(server.requests, isEmpty);
    });

    test(
      'ModelScope source uses pinned revision URLs and labels the manifest',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/models/org/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_modelScopeSource(server)],
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(server.requests, hasLength(files.length));
        for (final request in server.requests) {
          expect(
            request.path,
            startsWith('/models/org/repo/resolve/$_testRevision/'),
          );
        }
        expect(await store.readManifest(model.id), isNotNull);
        expect((await store.readManifest(model.id))?['source'], 'modelscope');
      },
    );

    test(
      'download falls back to the next source when the first fails',
      () async {
        final files = _qwenFiles();
        final failing = await startServer((request, _) async {
          await _respond(request, utf8.encode('unavailable'), status: 503);
        });
        final fallback = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(failing),
            _customSource(fallback),
          ],
        );
        final platform = _FakePlatform();
        final store = newStore(platform: platform);

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(failing.requests, hasLength(files.length));
        expect(fallback.requests, hasLength(files.length));
        expect(platform.proxyCalls, 0);
        expect((await store.readManifest(model.id))?['source'], 'mirror');
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
          );
        }
      },
    );

    test(
      'ModelScope connection failure retries through the system proxy and labels manifest modelscope',
      () async {
        final files = _qwenFiles();
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final proxy = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/models/org/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.modelScope(
              repo: 'org/repo',
              revision: _testRevision,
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
        expect(proxy.requests, hasLength(files.length));
        for (final request in proxy.requests) {
          expect(
            request.uri,
            contains('/models/org/repo/resolve/$_testRevision/'),
          );
        }
        expect(platform.proxyCalls, files.length);
        expect((await store.readManifest(model.id))?['source'], 'modelscope');
      },
    );

    test(
      'dual-source auto respects preferModelScope and falls back with accurate manifest source',
      () async {
        final files = _qwenFiles();

        // preferModelScope=true tries ModelScope first and does not touch HF.
        final hf1 = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final ms1 = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/models/org/repo/resolve/$_testRevision',
          );
        });
        final model1 = _modelFor(
          id: 'dual-auto-zh',
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(hf1),
            _modelScopeSource(ms1),
          ],
        );
        final store1 = newStore();
        await store1.download(
          model1,
          downloadSource: TranscriptionModelDownloadSource.auto,
          preferModelScope: true,
        );
        expect(store1.stateFor(model1.id).status, TranscriptionModelStatus.ready);
        expect(ms1.requests, hasLength(files.length));
        expect(hf1.requests, isEmpty);
        expect((await store1.readManifest(model1.id))?['source'], 'modelscope');

        // preferModelScope=true falls back from failing ModelScope to HF and
        // records 'huggingface' in manifest.json.
        final msFail = await startServer((request, _) async {
          await _respond(request, utf8.encode('down'), status: 503);
        });
        final hfFallback = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final model2 = _modelFor(
          id: 'dual-auto-fallback-hf',
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(hfFallback),
            _modelScopeSource(msFail),
          ],
        );
        final store2 = newStore();
        await store2.download(
          model2,
          downloadSource: TranscriptionModelDownloadSource.auto,
          preferModelScope: true,
        );
        expect(store2.stateFor(model2.id).status, TranscriptionModelStatus.ready);
        expect(msFail.requests, hasLength(files.length));
        expect(hfFallback.requests, hasLength(files.length));
        expect(
          (await store2.readManifest(model2.id))?['source'],
          'huggingface',
        );

        // preferModelScope=false tries HF first and falls back to ModelScope,
        // recording 'modelscope' in manifest.json.
        final hfFail = await startServer((request, _) async {
          await _respond(request, utf8.encode('down'), status: 503);
        });
        final msFallback = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/models/org/repo/resolve/$_testRevision',
          );
        });
        final model3 = _modelFor(
          id: 'dual-auto-fallback-ms',
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(hfFail),
            _modelScopeSource(msFallback),
          ],
        );
        final store3 = newStore();
        await store3.download(
          model3,
          downloadSource: TranscriptionModelDownloadSource.auto,
          preferModelScope: false,
        );
        expect(store3.stateFor(model3.id).status, TranscriptionModelStatus.ready);
        expect(hfFail.requests, hasLength(files.length));
        expect(msFallback.requests, hasLength(files.length));
        expect(
          (await store3.readManifest(model3.id))?['source'],
          'modelscope',
        );
      },
    );

    test(
      'explicit downloadSource filters candidates and ignores stale mirrorUrl',
      () async {
        final files = _qwenFiles();
        final hf = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final ms = await startServer((request, _) async {
          await _respond(request, utf8.encode('down'), status: 503);
        });
        final mirror = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'explicit-source-model',
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(hf),
            _modelScopeSource(ms),
          ],
        );

        // Explicit modelScope fails without falling back to HF or stale mirror.
        final store1 = newStore();
        await store1.download(
          model,
          mirrorUrl: mirror.url('/stale'),
          downloadSource: TranscriptionModelDownloadSource.modelScope,
        );
        expect(
          store1.stateFor(model.id).status,
          TranscriptionModelStatus.failed,
        );
        expect(ms.requests, isNotEmpty);
        expect(hf.requests, isEmpty);
        expect(mirror.requests, isEmpty);

        // Explicit huggingFace ignores stale mirrorUrl and succeeds from HF.
        final store2 = newStore();
        await store2.download(
          model,
          mirrorUrl: mirror.url('/stale'),
          downloadSource: TranscriptionModelDownloadSource.huggingFace,
        );
        expect(store2.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(hf.requests, hasLength(files.length));
        expect(mirror.requests, isEmpty);
        expect(
          (await store2.readManifest(model.id))?['source'],
          'huggingface',
        );

        // Explicit customMirror without mirrorUrl fails with invalidMirrorUrl.
        final modelNoMirror = _modelFor(
          id: 'custom-mirror-missing',
          files: files,
          sources: <TranscriptionModelSource>[
            _hfSource(hf),
            _modelScopeSource(ms),
          ],
        );
        final store3 = newStore();
        await store3.download(
          modelNoMirror,
          mirrorUrl: '   ',
          downloadSource: TranscriptionModelDownloadSource.customMirror,
        );
        expect(
          store3.stateFor(modelNoMirror.id).status,
          TranscriptionModelStatus.failed,
        );
        expect(
          store3.stateFor(modelNoMirror.id).error,
          TranscriptionModelErrors.invalidMirrorUrl,
        );
      },
    );

    test(
      'ModelScope HTTP 200 with matching Content-Range resumes by appending',
      () async {
        final files = _qwenFiles(weights: _payload(16384));
        final weightPayload = files['model.safetensors']!;
        const prefixLen = 4096;
        var weightRequests = 0;

        final server = await startServer((request, _) async {
          const prefix = '/models/org/repo/resolve/$_testRevision/';
          final rel = request.uri.path.substring(prefix.length);
          final payload = files[rel]!;
          final range = request.headers.value(HttpHeaders.rangeHeader);
          if (rel == 'model.safetensors' && range != null) {
            weightRequests++;
            final match = RegExp(r'^bytes=(\d+)-$').firstMatch(range)!;
            final offset = int.parse(match.group(1)!);
            final tail = payload.sublist(offset);
            // Simulate ModelScope CDN returning HTTP 200 with Content-Range
            // and remaining Content-Length instead of HTTP 206.
            await _respond(
              request,
              tail,
              status: HttpStatus.ok,
              contentLength: tail.length,
              contentRange:
                  'bytes $offset-${payload.length - 1}/${payload.length}',
            );
            return;
          }
          await _respond(request, payload, status: HttpStatus.ok);
        });

        final model = _modelFor(
          id: 'modelscope-200-range-resume',
          files: files,
          sources: <TranscriptionModelSource>[_modelScopeSource(server)],
        );
        final partFile = _stagingPartFile(root, model, '', 'model.safetensors');
        await partFile.parent.create(recursive: true);
        await partFile.writeAsBytes(
          weightPayload.sublist(0, prefixLen),
          flush: true,
        );

        final store = newStore();
        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(weightRequests, 1);
        final weightReq = server.requests.singleWhere(
          (r) => r.path.endsWith('/model.safetensors'),
        );
        expect(weightReq.range, 'bytes=$prefixLen-');
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weightPayload,
        );
        expect((await store.readManifest(model.id))?['source'], 'modelscope');
      },
    );

    test(
      'retired whisper-large-v3-turbo-asr-8bit directory is cleaned up on refresh without disrupting active models',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final activeModel = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(activeModel);
        expect(
          store.stateFor(activeModel.id).status,
          TranscriptionModelStatus.ready,
        );

        final retiredRoot = Directory(
          p.join(root.path, 'whisper-large-v3-turbo-asr-8bit'),
        );
        final legacyDir = Directory(p.join(retiredRoot.path, 'model'));
        await legacyDir.create(recursive: true);
        await File(p.join(legacyDir.path, 'config.json')).writeAsString('{}');
        await File(
          p.join(retiredRoot.path, 'manifest.json'),
        ).writeAsString(
          jsonEncode(<String, Object?>{
            'schema': 2,
            'catalogVersion': '2',
            'modelId': 'whisper-large-v3-turbo-asr-8bit',
          }),
        );

        await store.refresh();

        expect(
          await retiredRoot.exists(),
          isFalse,
          reason: 'retired catalog model directory must be reclaimed on refresh',
        );
        expect(
          store.stateFor('whisper-large-v3-turbo-asr-8bit').status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(
          store.stateFor(activeModel.id).status,
          TranscriptionModelStatus.ready,
        );
        expect(await store.readyDirectory(activeModel), isNotNull);
        expect(
          store.stateFor(TranscriptionModelCatalog.defaultModelId).status,
          TranscriptionModelStatus.notDownloaded,
        );
      },
    );
  });

  group('direct connection and system proxy fallback', () {
    test(
      'default HttpClient is forced DIRECT and ignores proxy settings',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final clients = <_RecordingHttpClient>[];
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_hfSource(server)],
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
        expect(clients, hasLength(files.length));
        final pinnedUri = Uri.parse(
          'https://huggingface.co/${model.repo}/resolve/'
          '${model.revision}/model.safetensors',
        );
        for (final client in clients) {
          expect(client.findProxyFunctions, hasLength(1));
          expect(client.findProxyFunctions.single(pinnedUri), 'DIRECT');
          expect(client.autoUncompressValues, <bool>[false]);
        }
        expect(platform.proxyCalls, 0);
      },
    );

    test(
      'HTTP 4xx/5xx responses never fall back to the system proxy and preserve real status',
      () async {
        final files = _qwenFiles();
        for (final status in <int>[404, 503]) {
          final direct = await startServer((request, _) async {
            await _respond(request, utf8.encode('http error'), status: status);
          });
          final proxy = await startServer((request, _) async {
            await _serveDirectory(
              request,
              files,
              prefix: '/test/repo/resolve/$_testRevision',
            );
          });
          final model = _modelFor(
            id: 'no-proxy-http-$status-${modelCounter++}',
            files: files,
            sources: <TranscriptionModelSource>[_hfSource(direct)],
          );
          final platform = _FakePlatform()
            ..proxySettings = <String, Object?>{
              'httpProxy': '127.0.0.1',
              'httpPort': proxy.port,
              'proxyAutoConfig': true,
            };
          final store = newStore(platform: platform);

          await store.download(model);

          final state = store.stateFor(model.id);
          expect(state.status, TranscriptionModelStatus.failed, reason: '$status');
          expect(
            state.error,
            '${TranscriptionModelErrors.httpStatusPrefix}$status',
            reason: '$status',
          );
          expect(proxy.requests, isEmpty, reason: 'HTTP $status must not use proxy');
          expect(platform.proxyCalls, 0, reason: 'HTTP $status must not query proxy');
        }
      },
    );

    test(
      'Hugging Face connection failure retries through the system proxy',
      () async {
        final files = _qwenFiles();
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final proxy = await startServer((request, _) async {
          await _serveDirectory(
            request,
            files,
            prefix: '/test/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              revision: _testRevision,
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
        expect(proxy.requests, hasLength(files.length));
        expect(platform.proxyCalls, files.length);
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
          );
        }
      },
    );

    test('proxy retry happens once per attempt and bounded retries surface the proxy status', () async {
      final files = _qwenFiles();
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();
      final proxy = await startServer((request, _) async {
        await _respond(request, utf8.encode('proxy fail'), status: 502);
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            revision: _testRevision,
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

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}502');
      expect(proxy.requests, isNotEmpty);
      expect(proxy.requests.length, greaterThan(files.length));
      expect(proxy.requests.length, lessThanOrEqualTo(files.length * 3));
      expect(platform.proxyCalls, greaterThanOrEqualTo(1));
      expect(platform.proxyCalls, lessThanOrEqualTo(files.length * 3));
      expect(await _stagingRoot(root, model).exists(), isFalse);
    });

    test('empty proxy settings add no proxy retry; transient file retries are bounded', () async {
      final files = _qwenFiles();
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            revision: _testRevision,
            baseUrl: 'http://127.0.0.1:$deadPort',
          ),
        ],
      );
      final platform = _FakePlatform();
      final store = newStore(platform: platform);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.networkFailed);
      expect(platform.proxyCalls, greaterThanOrEqualTo(1));
      expect(platform.proxyCalls, lessThanOrEqualTo(files.length * 3));
    });

    test('socks-only and PAC-only settings report proxy-unsupported without retrying on network failure', () async {
      final proxySettingsCases = <String, Map<String, Object?>>{
        'socks': <String, Object?>{
          'socksProxy': '127.0.0.1',
          'socksPort': 1080,
        },
        'pac': <String, Object?>{'proxyAutoConfig': true},
      };
      for (final entry in proxySettingsCases.entries) {
        final files = _qwenFiles();
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final model = _modelFor(
          id: 'proxy-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              revision: _testRevision,
              baseUrl: 'http://127.0.0.1:$deadPort',
            ),
          ],
        );
        final platform = _FakePlatform()..proxySettings = entry.value;
        final store = newStore(platform: platform);

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(
          state.status,
          TranscriptionModelStatus.failed,
          reason: entry.key,
        );
        expect(
          state.error,
          TranscriptionModelErrors.proxyUnsupported,
          reason: entry.key,
        );
        expect(platform.proxyCalls, greaterThanOrEqualTo(1), reason: entry.key);
        expect(
          platform.proxyCalls,
          lessThanOrEqualTo(files.length),
          reason: entry.key,
        );
        expect(await _stagingRoot(root, model).exists(), isFalse);
      }
    });

    test(
      'multi-source auto keeps retrying direct-reachable source when another source hits PAC/SOCKS unsupported',
      () async {
        final files = _qwenFiles();
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final perPathCalls = <String, int>{};
        final reachable = await startServer((request, _) async {
          final count = (perPathCalls[request.uri.path] ?? 0) + 1;
          perPathCalls[request.uri.path] = count;
          if (count == 1) {
            await _respond(request, utf8.encode('retry me'), status: 503);
            return;
          }
          await _serveDirectory(
            request,
            files,
            prefix: '/models/org/repo/resolve/$_testRevision',
          );
        });
        final model = _modelFor(
          id: 'pac-auto-retry-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              revision: _testRevision,
              baseUrl: 'http://127.0.0.1:$deadPort',
            ),
            _modelScopeSource(reachable),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{'proxyAutoConfig': true};
        final store = newStore(platform: platform);

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect((await store.readManifest(model.id))?['source'], 'modelscope');
      },
    );

    test(
      'multi-source auto does not surface proxyUnsupported when a candidate returned HTTP 404',
      () async {
        final files = _qwenFiles();
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = probe.port;
        await probe.close();
        final notFound = await startServer((request, _) async {
          await _respond(request, utf8.encode('missing'), status: 404);
        });
        final model = _modelFor(
          id: 'pac-auto-404-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[
            TranscriptionModelSource.huggingFace(
              repo: 'test/repo',
              revision: _testRevision,
              baseUrl: 'http://127.0.0.1:$deadPort',
            ),
            _modelScopeSource(notFound),
          ],
        );
        final platform = _FakePlatform()
          ..proxySettings = <String, Object?>{'proxyAutoConfig': true};
        final store = newStore(platform: platform);

        await store.download(model);

        final state = store.stateFor(model.id);
        expect(state.status, TranscriptionModelStatus.failed);
        expect(state.error, '${TranscriptionModelErrors.httpStatusPrefix}404');
      },
    );

    test(
      'HTTP 416 on resumed .part discards partial and succeeds on clean byte-0 retry',
      () async {
        final weights = _payload(4096, seed: 29);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 1024;
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors' &&
              request.headers.value(HttpHeaders.rangeHeader) != null) {
            await _respond(
              request,
              utf8.encode('range not satisfiable'),
              status: HttpStatus.requestedRangeNotSatisfiable,
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'resume-416-recover-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          '',
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        final weightReqs = server.requests
            .where((r) => r.path == '/model.safetensors')
            .toList();
        expect(weightReqs, hasLength(2));
        expect(weightReqs[0].range, 'bytes=$prefixLength-');
        expect(weightReqs[1].range, isNull);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test(
      'bad 206 on resumed .part discards partial and succeeds on clean byte-0 retry',
      () async {
        final weights = _payload(4096, seed: 31);
        final files = _qwenFiles(weights: weights);
        const prefixLength = 1024;
        final server = await startServer((request, _) async {
          if (request.uri.path == '/model.safetensors' &&
              request.headers.value(HttpHeaders.rangeHeader) != null) {
            await _respond(
              request,
              weights.sublist(prefixLength, weights.length - 1),
              status: HttpStatus.partialContent,
              contentRange:
                  'bytes $prefixLength-${weights.length - 1}/${weights.length}',
            );
            return;
          }
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'resume-206-recover-${modelCounter++}',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        await _writeStagedPart(
          root,
          model,
          '',
          'model.safetensors',
          weights.sublist(0, prefixLength),
        );
        final store = newStore();

        await store.download(model);

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        final weightReqs = server.requests
            .where((r) => r.path == '/model.safetensors')
            .toList();
        expect(weightReqs, hasLength(2));
        expect(weightReqs[0].range, 'bytes=$prefixLength-');
        expect(weightReqs[1].range, isNull);
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          weights,
        );
      },
    );

    test('mirror URL containing userinfo is rejected', () async {
      final files = _qwenFiles();
      final model = _modelFor(
        id: 'mirror-userinfo-${modelCounter++}',
        files: files,
        sources: const <TranscriptionModelSource>[],
      );
      final store = newStore();

      await store.download(
        model,
        downloadSource: TranscriptionModelDownloadSource.customMirror,
        mirrorUrl: 'https://alice:secret@mirror.example.com/models',
      );

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.invalidMirrorUrl);
    });

    test('integrity failures are not retried through the proxy', () async {
      final expected = _payload(2048, seed: 1);
      final served = _payload(2048, seed: 2);
      final files = _qwenFiles(weights: expected);
      final servedFiles = _qwenFiles(weights: served);
      final direct = await startServer((request, _) async {
        await _serveDirectory(
          request,
          servedFiles,
          prefix: '/test/repo/resolve/$_testRevision',
        );
      });
      final proxy = await startServer((request, _) async {
        await _serveDirectory(
          request,
          files,
          prefix: '/test/repo/resolve/$_testRevision',
        );
      });
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[_hfSource(direct)],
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
      expect(direct.requests, isNotEmpty);
      expect(proxy.requests, isEmpty);
      expect(platform.proxyCalls, 0);
    });

    test('proxy settings read failure does not throw or retry', () async {
      final files = _qwenFiles();
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();
      final model = _modelFor(
        files: files,
        sources: <TranscriptionModelSource>[
          TranscriptionModelSource.huggingFace(
            repo: 'test/repo',
            revision: _testRevision,
            baseUrl: 'http://127.0.0.1:$deadPort',
          ),
        ],
      );
      final platform = _FakePlatform()..proxyError = StateError('boom');
      final store = newStore(platform: platform);

      await store.download(model);

      final state = store.stateFor(model.id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.networkFailed);
      expect(platform.proxyCalls, greaterThanOrEqualTo(1));
    });
  });

  group('legacy migration and refresh cleanup', () {
    test('refresh trashes catalogVersion 1 and legacy GGUF directories', () async {
      Future<void> writeManifest(
        String id,
        Map<String, Object?> manifest,
      ) async {
        final file = File(p.join(root.path, id, 'manifest.json'));
        await file.parent.create(recursive: true);
        await file.writeAsString(jsonEncode(manifest), flush: true);
      }

      final legacyId = 'qwen3-asr-0.6b-q4km';
      final legacyDir = Directory(p.join(root.path, legacyId));
      await legacyDir.create(recursive: true);
      await writeManifest(legacyId, <String, Object?>{
        'modelId': legacyId,
        'sha256':
            '5b58f32a58ffa2c8783e0b0963485623e286e6272d953dfc9e28bc3447dee0c0',
        'bytes': 589560480,
        'source':
            'https://huggingface.co/handy-computer/Qwen3-ASR-0.6B-gguf/'
            'resolve/main/Qwen3-ASR-0.6B-Q4_K_M.gguf',
        'license': 'Apache-2.0',
        'downloadedAt': '2026-01-01T00:00:00.000Z',
        'catalogVersion': '1',
      });
      await File(p.join(legacyDir.path, 'Qwen3-ASR-0.6B-Q4_K_M.gguf'))
          .writeAsBytes(List<int>.filled(128, 1), flush: true);
      await File(p.join(legacyDir.path, 'Qwen3-ASR-0.6B-Q4_K_M.gguf.part'))
          .writeAsBytes(List<int>.filled(16, 2), flush: true);

      final manifestlessDir = Directory(p.join(root.path, 'whisper-base-q8_0'));
      await manifestlessDir.create(recursive: true);
      await File(p.join(manifestlessDir.path, 'whisper-base-Q8_0.gguf'))
          .writeAsBytes(List<int>.filled(64, 3), flush: true);
      await File(p.join(manifestlessDir.path, 'whisper-base-Q8_0.gguf.part'))
          .writeAsBytes(List<int>.filled(8, 4), flush: true);

      const glmId = 'glm-asr-nano-2512-4bit';
      final glmDir = Directory(p.join(root.path, glmId));
      await glmDir.create(recursive: true);
      await writeManifest(glmId, <String, Object?>{
        'schema': 2,
        'modelId': glmId,
        'catalogVersion': '1',
        'repo': 'mlx-community/GLM-ASR-Nano-2512-4bit',
        'revision': '35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef',
        'license': 'MIT',
        'source': 'huggingface',
        'downloadedAt': '2026-01-01T00:00:00.000Z',
        'fileCount': 1,
        'bytes': 128,
        'files': <Map<String, Object?>>[
          <String, Object?>{
            'path': 'model.gguf',
            'bytes': 128,
            'sha256': '88f3f3e72a7e8c486d599bf5c4a5c9ce9410739cfb55e45780e466bbd2a22c57',
          },
        ],
        'entry': <String, Object?>{'family': 'glmasr', 'config': 'config.json'},
      });
      await File(p.join(glmDir.path, 'model.gguf'))
          .writeAsBytes(List<int>.filled(128, 5), flush: true);

      const noSchemaId = 'old-no-schema';
      final noSchemaDir = Directory(p.join(root.path, noSchemaId));
      await noSchemaDir.create(recursive: true);
      await writeManifest(noSchemaId, <String, Object?>{
        'modelId': noSchemaId,
        'catalogVersion': '2',
        'bytes': 1,
      });

      final orphanPart = File(p.join(root.path, 'orphan.part'));
      await orphanPart.writeAsString('orphan');

      final store = newStore();
      await store.refresh();
      await store.refresh();

      for (final id in <String>[
        legacyId,
        'whisper-base-q8_0',
        glmId,
        noSchemaId,
      ]) {
        expect(
          await Directory(p.join(root.path, id)).exists(),
          isFalse,
          reason: id,
        );
      }
      expect(await orphanPart.exists(), isFalse);
      expect(await _rootTrash(root).exists(), isFalse);
      final remainingParts = await root
          .list(recursive: true, followLinks: false)
          .where((entity) => entity is File && entity.path.endsWith('.part'))
          .toList();
      expect(remainingParts, isEmpty);
      expect(await store.readManifest(glmId), isNull);
      expect(
        store.stateFor(glmId).status,
        TranscriptionModelStatus.notDownloaded,
      );
      expect(
        store.stateFor('qwen3-asr-0.6b-q4km').status,
        TranscriptionModelStatus.notDownloaded,
      );
    });

    test(
      'refresh cleans internal residuals and keeps a committed model ready',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(model);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);

        final stagingResidual = File(
          p.join(_stagingRoot(root, model).path, 'old-run', 'config.json.part'),
        );
        await stagingResidual.parent.create(recursive: true);
        await stagingResidual.writeAsString('stale');
        final trashResidual = File(
          p.join(_trashRoot(root, model).path, 'old', 'config.json'),
        );
        await trashResidual.parent.create(recursive: true);
        await trashResidual.writeAsString('old');
        final strayFile = File(
          p.join(_modelRoot(root, model).path, 'stray.bin'),
        );
        await strayFile.writeAsString('stray');
        final nestedPart = File(
          p.join(_readyDir(root, model).path, 'deep', 'leftover.part'),
        );
        await nestedPart.parent.create(recursive: true);
        await nestedPart.writeAsString('leftover');
        final rootTrashResidual = File(
          p.join(_rootTrash(root).path, 'legacy', 'model'),
        );
        await rootTrashResidual.parent.create(recursive: true);
        await rootTrashResidual.writeAsString('legacy');

        await store.refresh();

        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);
        expect(await store.readyDirectory(model), isNotNull);
        expect(await _stagingRoot(root, model).exists(), isFalse);
        expect(await _trashRoot(root, model).exists(), isFalse);
        expect(await strayFile.exists(), isFalse);
        expect(await nestedPart.exists(), isFalse);
        expect(await _rootTrash(root).exists(), isFalse);
        expect(await _manifestPath(root, model).exists(), isTrue);
        for (final entry in files.entries) {
          expect(
            await _contentFile(root, model, entry.key).readAsBytes(),
            entry.value,
          );
        }
      },
    );

    test(
      'refresh recovers a model stranded in .trash when model/ is missing',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'trash-recovery-model',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final store = newStore();
        await store.download(model);
        expect(store.stateFor(model.id).status, TranscriptionModelStatus.ready);

        final trashDir = Directory(
          p.join(_trashRoot(root, model).path, 'stranded-crash'),
        );
        await trashDir.parent.create(recursive: true);
        await _readyDir(root, model).rename(trashDir.path);
        expect(await _readyDir(root, model).exists(), isFalse);

        final restarted = newStore();
        restarted.stateOf(model);
        await restarted.refresh();

        expect(await _readyDir(root, model).exists(), isTrue);
        expect(await _trashRoot(root, model).exists(), isFalse);
        expect(
          restarted.stateFor(model.id).status,
          TranscriptionModelStatus.ready,
        );
        expect(
          await _contentFile(root, model, 'model.safetensors').readAsBytes(),
          files['model.safetensors'],
        );
      },
    );

    test(
      'refresh does not overwrite newer state after an awaited scan',
      () async {
        final files = _qwenFiles();
        final server = await startServer((request, _) async {
          await _serveDirectory(request, files);
        });
        final model = _modelFor(
          id: 'refresh-generation-model',
          files: files,
          sources: <TranscriptionModelSource>[_customSource(server)],
        );
        final seedStore = newStore();
        await seedStore.download(model);
        expect(
          seedStore.stateFor(model.id).status,
          TranscriptionModelStatus.ready,
        );

        final restarted = _GatedReadyDirectoryStore(
          rootOverride: root,
          gateModelId: model.id,
        );
        stores.add(restarted);
        restarted.stateOf(model);
        final refreshFuture = restarted.refresh();
        await restarted.readyStarted.future.timeout(const Duration(seconds: 5));
        await restarted.deleteModel(model.id);
        restarted.gate.complete();
        await refreshFuture.timeout(const Duration(seconds: 5));

        expect(
          restarted.stateFor(model.id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await _readyDir(root, model).exists(), isFalse);
      },
    );

    test(
      'refresh keeps model directories without a readable manifest intact',
      () async {
        const id = 'unreadable-manifest-model';
        final ready = Directory(p.join(root.path, id, 'model'));
        await ready.create(recursive: true);
        final onlyFile = File(p.join(ready.path, 'only.bin'));
        await onlyFile.writeAsString('only');
        final manifest = File(p.join(root.path, id, 'manifest.json'));
        await manifest.writeAsString('{bad json');

        const noManifestId = 'no-manifest-model';
        final noManifestReady = Directory(
          p.join(root.path, noManifestId, 'model'),
        );
        await noManifestReady.create(recursive: true);
        final noManifestFile = File(
          p.join(noManifestReady.path, 'config.json'),
        );
        await noManifestFile.writeAsString('{}');

        final store = newStore();
        await store.refresh();

        expect(await onlyFile.exists(), isTrue);
        expect(await manifest.exists(), isTrue);
        expect(await store.readManifest(id), isNull);
        expect(
          store.stateFor(id).status,
          TranscriptionModelStatus.notDownloaded,
        );
        expect(await noManifestFile.exists(), isTrue);
        expect(
          store.stateFor(noManifestId).status,
          TranscriptionModelStatus.notDownloaded,
        );
      },
    );
  });
}

int _indexOfBytes(List<int> haystack, List<int> needle) {
  if (needle.isEmpty) return 0;
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var matched = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return i;
  }
  return -1;
}
