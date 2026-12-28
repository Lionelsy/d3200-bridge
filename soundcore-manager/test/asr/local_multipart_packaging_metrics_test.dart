// Bounded local-file transcription metrics.
//
// Exercises the bounded decode path end to end through the real profile
// runners and adapters against loopback fakes that read every request as a
// stream and never buffer a whole one. Each synthetic WAV is written
// incrementally to a temporary file (44-byte header declaring the data length
// plus repeated non-silent PCM in writes of at most 64 KiB) and deleted in
// teardown; no fixture is ever built as one in-memory buffer.
//
// This file pins the bounded source and streaming request surface and prints
// one metrics line per case:
//   case=<name> minutes=<m> maxMainGapMs=<n> peakChunkBytes=<n>
//   peakSegmentBytes=<n> segmentCapBytes=<n> cancelLatencyMs=<n|n/a>
//   requests=<n> bodyBytes=<n> offsetsEqualBaseline=<bool|n/a>
//   bytesEqualSyncBuild=<bool|n/a> maxRssDeltaBytes=<n> elapsedMs=<n>
//   bodyNextPeakBytes=<n|n/a>
// Assertions cover counts, byte equality, bounds and cancel reached only; the
// timings are printed, never asserted.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_protocol.dart';
import 'package:anker_recorder/platform/asr_service/adapters/inference_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_cloud_fakes.dart';
import '../support/asr_fakes.dart';

const String _localEngineToken = 'local-engine-test-token-0123456789abcdef';
const String _fakeModelDirectory = '/tmp/d3200-fake-model/model';
const int _fnvOffset = 0xcbf29ce484222325;
const int _fnvPrime = 0x100000001b3;
const int _mainThreadPackagingBudgetBytes = 512 * 1024;
const int _maxStreamChunkBytes = 65536;

late AppTestRoot _root;

// ── Hashing and synthetic audio ────────────────────────────────────────────

int _foldHash(int hash, List<int> bytes) {
  var h = hash;
  for (var i = 0; i < bytes.length; i++) {
    h = (h ^ bytes[i]) * _fnvPrime;
  }
  return h;
}

bool _intListEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// One period of the non-silent synthetic PCM pattern: 128 samples (256 B) at
/// 16 kHz, 192 samples (384 B) at 48 kHz. Amplitude stays well above the
/// silence-gate threshold so segmenters cut exactly at their limits.
Uint8List _syntheticPeriod(int sampleRate) {
  final samples = sampleRate == 16000 ? 128 : 192;
  final bytes = Uint8List(samples * 2);
  final view = ByteData.sublistView(bytes);
  final span = samples ~/ 8;
  final half = samples ~/ 16;
  for (var i = 0; i < samples; i++) {
    view.setInt16(i * 2, ((i % span) - half) * 500, Endian.little);
  }
  return bytes;
}

Uint8List _patternBytes(int length, Uint8List period) {
  final bytes = Uint8List(length);
  final pLen = period.length;
  var idx = 0;
  for (var i = 0; i < length; i++) {
    bytes[i] = period[idx];
    idx++;
    if (idx == pLen) idx = 0;
  }
  return bytes;
}

int _periodDigest(Uint8List period, int startOffset, int length) {
  var h = _fnvOffset;
  final pLen = period.length;
  var idx = startOffset % pLen;
  for (var i = 0; i < length; i++) {
    h = (h ^ period[idx]) * _fnvPrime;
    idx++;
    if (idx == pLen) idx = 0;
  }
  return h;
}

int _expectedWavDigest(
  Uint8List period,
  int startOffset,
  int length,
  List<int> header,
) {
  var h = _foldHash(_fnvOffset, header);
  final pLen = period.length;
  var idx = startOffset % pLen;
  for (var i = 0; i < length; i++) {
    h = (h ^ period[idx]) * _fnvPrime;
    idx++;
    if (idx == pLen) idx = 0;
  }
  return h;
}

Uint8List _pcmWavHeader({required int sampleRate, required int dataLength}) {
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
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  return header.buffer.asUint8List();
}

int _expectedPcm16Bytes(int sampleRate, int seconds) {
  final dataLength = sampleRate * 2 * seconds;
  return sampleRate == 16000
      ? dataLength
      : 2 * ((dataLength ~/ 2) ~/ 3);
}

/// Writes a synthetic mono PCM16 WAV incrementally: a 44-byte header that
/// declares [seconds], then repeated blocks of at most 64 KiB.
Future<String> _writeSyntheticWav(
  Directory dir,
  int fileId, {
  required int seconds,
  required int sampleRate,
}) async {
  final dataLength = sampleRate * 2 * seconds;
  final path = p.join(dir.path, '$fileId.wav');
  final raf = await File(path).open(mode: FileMode.write);
  try {
    await raf.writeFrom(
      _pcmWavHeader(sampleRate: sampleRate, dataLength: dataLength),
    );
    final block = _patternBytes(61440, _syntheticPeriod(sampleRate));
    var remaining = dataLength;
    while (remaining > 0) {
      final take = remaining < block.length ? remaining : block.length;
      await raf.writeFrom(block, 0, take);
      remaining -= take;
    }
  } finally {
    await raf.close();
  }
  return path;
}

Future<Directory> _tempScratch(String prefix) async {
  final dir = await Directory.systemTemp.createTemp(prefix);
  addTearDown(() async {
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
  return dir;
}

// ── Main-thread gap probe ──────────────────────────────────────────────────

class _GapProbe {
  final Stopwatch _clock = Stopwatch();
  Timer? _timer;
  Duration _last = Duration.zero;
  double maxGapMs = 0;
  int ticks = 0;

  void start() {
    _clock
      ..reset()
      ..start();
    _last = Duration.zero;
    maxGapMs = 0;
    ticks = 0;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = _clock.elapsed;
      final gapMs = (now - _last).inMicroseconds / 1000.0;
      if (gapMs > maxGapMs) maxGapMs = gapMs;
      _last = now;
      ticks++;
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _clock.stop();
  }
}

// ── Streaming loopback HTTP server ─────────────────────────────────────────

class _RecordedHttpRequest {
  _RecordedHttpRequest({
    required this.index,
    required this.method,
    required this.path,
    required this.queryParameters,
    required this.headers,
    required this.mimeType,
    required this.declaredContentLength,
    required this.transferEncoding,
  });

  final int index;
  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final Map<String, String> headers;
  final String? mimeType;
  final int declaredContentLength;
  final String? transferEncoding;

  int receivedBytes = 0;
  String? boundary;
  Uint8List? wavHeaderBytes;
  int? wavDataLength;
  int pcmBytes = 0;
  int pcmDigest = _fnvOffset;
  int wavDigest = _fnvOffset;
  bool patternChecked = false;
  bool pcmMatchesPattern = true;
  bool multipartOk = false;
  final Map<String, String> fields = <String, String>{};
  Uint8List? rawBody;
  int rawDigest = _fnvOffset;
  bool aborted = false;
}

/// Incremental parser for one multipart request with a single `file` part
/// followed by plain text fields. It streams PCM straight into a hash and a
/// pattern comparison, so no request body is buffered in memory.
class _MultipartParser {
  _MultipartParser({
    required this.record,
    required this.boundary,
    required this.period,
    required this.baseOffset,
  });

  final _RecordedHttpRequest record;
  final String boundary;
  final Uint8List? period;
  final int baseOffset;
  final List<int> _pending = <int>[];
  final List<int> _header = <int>[];
  final List<int> _epilogue = <int>[];
  int _state = 0;
  int _pcmRemaining = 0;
  bool _failed = false;

  void add(List<int> chunk) {
    if (_failed) return;
    _pending.addAll(chunk);
    _drain();
  }

  void _drain() {
    var progressed = true;
    while (progressed && !_failed) {
      progressed = false;
      if (_state == 0) {
        final end = _headerEnd(_pending);
        if (end >= 0) {
          final headers = latin1.decode(_pending.sublist(0, end));
          _pending.removeRange(0, end + 4);
          if (!headers.contains('name="file"')) {
            _failed = true;
            return;
          }
          _state = 1;
          progressed = true;
        }
      } else if (_state == 1) {
        final take = math.min(44 - _header.length, _pending.length);
        if (take > 0) {
          _header.addAll(_pending.sublist(0, take));
          _pending.removeRange(0, take);
          progressed = true;
        }
        if (_header.length == 44) {
          _onWavHeader(Uint8List.fromList(_header));
          if (_failed) return;
          _state = 2;
          _pcmRemaining = record.wavDataLength!;
          if (_pcmRemaining == 0) _state = 3;
        }
      } else if (_state == 2) {
        final take = math.min(_pcmRemaining, _pending.length);
        if (take > 0) {
          _consumePcm(_pending, take);
          _pending.removeRange(0, take);
          _pcmRemaining -= take;
          progressed = true;
        }
        if (_pcmRemaining == 0) _state = 3;
      } else if (_pending.isNotEmpty) {
        _epilogue.addAll(_pending);
        _pending.clear();
        progressed = true;
      }
    }
  }

  int _headerEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 0x0d &&
          bytes[i + 1] == 0x0a &&
          bytes[i + 2] == 0x0d &&
          bytes[i + 3] == 0x0a) {
        return i;
      }
    }
    return -1;
  }

  void _onWavHeader(Uint8List header) {
    record.wavHeaderBytes = header;
    final probe = WavProbe.tryParse(header);
    final chunksOk =
        header[0] == 0x52 &&
        header[1] == 0x49 &&
        header[2] == 0x46 &&
        header[3] == 0x46 &&
        header[8] == 0x57 &&
        header[9] == 0x41 &&
        header[10] == 0x56 &&
        header[11] == 0x45 &&
        header[36] == 0x64 &&
        header[37] == 0x61 &&
        header[38] == 0x74 &&
        header[39] == 0x61;
    if (probe == null ||
        !chunksOk ||
        probe.channels != 1 ||
        probe.sampleRate != 16000 ||
        probe.bitsPerSample != 16 ||
        probe.byteRate != 32000 ||
        probe.blockAlign != 2) {
      _failed = true;
      return;
    }
    record.wavDataLength = probe.dataLength;
    record.wavDigest = _foldHash(_fnvOffset, header);
  }

  void _consumePcm(List<int> data, int take) {
    final p = period;
    final pLen = p?.length ?? 0;
    var h = record.pcmDigest;
    var wh = record.wavDigest;
    var matches = record.pcmMatchesPattern;
    var idx = p == null ? 0 : (baseOffset + record.pcmBytes) % pLen;
    for (var i = 0; i < take; i++) {
      final b = data[i];
      h = (h ^ b) * _fnvPrime;
      wh = (wh ^ b) * _fnvPrime;
      if (p != null) {
        if (b != p[idx]) matches = false;
        idx++;
        if (idx == pLen) idx = 0;
      }
    }
    record.pcmDigest = h;
    record.wavDigest = wh;
    record.pcmMatchesPattern = matches;
    record.patternChecked = p != null;
    record.pcmBytes += take;
  }

  void finish() {
    if (_failed) return;
    if (_state != 3) {
      _failed = true;
      return;
    }
    final text = latin1.decode(_epilogue);
    if (!text.endsWith('--$boundary--\r\n')) {
      _failed = true;
      return;
    }
    for (final raw in text.split('--$boundary')) {
      var segment = raw;
      if (segment.isEmpty || segment.startsWith('--')) continue;
      if (segment.startsWith('\r\n')) segment = segment.substring(2);
      if (segment.endsWith('\r\n')) {
        segment = segment.substring(0, segment.length - 2);
      }
      if (segment.isEmpty) continue;
      final sep = segment.indexOf('\r\n\r\n');
      if (sep < 0) {
        _failed = true;
        return;
      }
      final match = RegExp(
        r'name="([^"]*)"',
      ).firstMatch(segment.substring(0, sep));
      if (match == null) {
        _failed = true;
        return;
      }
      record.fields[match.group(1)!] = segment.substring(sep + 4);
    }
    record.multipartOk = true;
  }
}

class _MetricsHttpServer {
  _MetricsHttpServer._(
    this._server, {
    required this.jsonFor,
    this.pcmPeriod,
    this.pcmBaseOffset,
    this.captureRawBody = false,
    this.onRequestChunk,
  });

  static Future<_MetricsHttpServer> start({
    required Map<String, Object?> Function(
      int index,
      _RecordedHttpRequest record,
    )
    jsonFor,
    Uint8List? pcmPeriod,
    int Function(_RecordedHttpRequest record)? pcmBaseOffset,
    bool captureRawBody = false,
    Future<void> Function(_RecordedHttpRequest record)? onRequestChunk,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final metrics = _MetricsHttpServer._(
      server,
      jsonFor: jsonFor,
      pcmPeriod: pcmPeriod,
      pcmBaseOffset: pcmBaseOffset,
      captureRawBody: captureRawBody,
      onRequestChunk: onRequestChunk,
    );
    server.listen(metrics._handle, onError: (_) {});
    return metrics;
  }

  final HttpServer _server;
  final Map<String, Object?> Function(int index, _RecordedHttpRequest record)
  jsonFor;
  final Uint8List? pcmPeriod;
  final int Function(_RecordedHttpRequest record)? pcmBaseOffset;
  final bool captureRawBody;
  final Future<void> Function(_RecordedHttpRequest record)? onRequestChunk;
  final List<_RecordedHttpRequest> records = <_RecordedHttpRequest>[];

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    final record = _RecordedHttpRequest(
      index: records.length,
      method: request.method,
      path: request.uri.path,
      queryParameters: Map<String, String>.from(request.uri.queryParameters),
      headers: headers,
      mimeType: request.headers.contentType?.mimeType,
      declaredContentLength: request.contentLength,
      transferEncoding: request.headers.value('transfer-encoding'),
    );
    records.add(record);
    final boundary = request.headers.contentType?.parameters['boundary'];
    _MultipartParser? parser;
    if (request.headers.contentType?.mimeType == 'multipart/form-data' &&
        boundary != null &&
        boundary.isNotEmpty) {
      record.boundary = boundary;
      parser = _MultipartParser(
        record: record,
        boundary: boundary,
        period: pcmPeriod,
        baseOffset: pcmBaseOffset?.call(record) ?? 0,
      );
    }
    final rawBuilder = captureRawBody ? BytesBuilder(copy: false) : null;
    try {
      await for (final chunk in request) {
        record.receivedBytes += chunk.length;
        if (parser != null) {
          parser.add(chunk);
        } else {
          record.rawDigest = _foldHash(record.rawDigest, chunk);
          rawBuilder?.add(chunk);
        }
        final hook = onRequestChunk;
        if (hook != null) await hook(record);
      }
    } catch (_) {
      record.aborted = true;
    }
    if (rawBuilder != null) record.rawBody = rawBuilder.takeBytes();
    parser?.finish();
    if (record.aborted) return;
    try {
      request.response.persistentConnection = false;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(jsonFor(record.index, record)));
      await request.response.close();
    } catch (_) {
      // The client may have aborted while the response was being written.
    }
  }
}

// ── Observing HTTP client ──────────────────────────────────────────────────

class _ObservedRequest {
  _ObservedRequest({
    required this.method,
    required this.path,
    required this.contentLength,
    required this.hasStreamingBody,
    required this.streamingBodyContentLength,
    required this.bodyBytesLength,
  });

  final String method;
  final String path;
  final int contentLength;
  final bool hasStreamingBody;
  final int? streamingBodyContentLength;
  final int bodyBytesLength;
}

class _ObservingHttpClient extends AsrHttpClient {
  final List<_ObservedRequest> requests = <_ObservedRequest>[];

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    final body = request.streamingBody;
    requests.add(
      _ObservedRequest(
        method: request.method,
        path: request.uri.path,
        contentLength: request.contentLength,
        hasStreamingBody: body != null,
        streamingBodyContentLength: body?.contentLength,
        bodyBytesLength: request.bodyBytes.length,
      ),
    );
    return super.send(
      request,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    );
  }
}

// ── Local engine fakes ─────────────────────────────────────────────────────

class _FakeProcess implements Process {
  _FakeProcess() {
    _stdin.stream.listen(stdinBytes.addAll, onDone: _stdinDone);
  }

  @override
  final int pid = 4343;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<int> stdinBytes = <int>[];
  bool stdinClosed = false;
  late final IOSink _stdinSink = IOSink(_stdin.sink);

  void _stdinDone() {
    stdinClosed = true;
  }

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    finish(signal == ProcessSignal.sigkill ? -9 : -15);
    return true;
  }

  void emit(String line) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode('$line\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) _stderr.close();
    if (!_stdout.isClosed) _stdout.close();
  }
}

class _FakePlatform implements ModelTransferPlatform {
  @override
  Future<int> beginActivity(String reason) async => 1;

  @override
  Future<void> endActivity(int id) async {}

  @override
  Future<int> availableDiskBytes(String path) async => 1 << 30;

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      const <String, Object?>{};
}

class _EngineRig {
  _EngineRig({required int port}) : platform = _FakePlatform() {
    engine = TranscriptionEngineService.forTesting(
      launcher: (args) async {
        launches.add(List<String>.of(args));
        final process = _FakeProcess();
        processes.add(process);
        process.emit('pcm2text starting');
        process.emit('pcm2text model-loading');
        process.emit('pcm2text ready {"port":$port}');
        return process;
      },
      platform: platform,
      retryBase: const Duration(milliseconds: 1),
      readyTimeout: const Duration(seconds: 3),
      stableRun: const Duration(seconds: 30),
      maxRestartAttempts: 2,
      logSink: (_) {},
      tokenFactory: () => _localEngineToken,
    );
  }

  final _FakePlatform platform;
  final List<List<String>> launches = <List<String>>[];
  final List<_FakeProcess> processes = <_FakeProcess>[];
  late final TranscriptionEngineService engine;
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore({this.readyDirectoryPath}) {
    if (readyDirectoryPath != null) {
      readyIds.add(TranscriptionModelCatalog.defaultModelId);
    }
  }

  String? readyDirectoryPath;
  final Set<String> readyIds = <String>{};

  @override
  Future<void> refresh() async {}

  @override
  TranscriptionModelState stateFor(String modelId) {
    final model = TranscriptionModelCatalog.byId(modelId);
    final ready = readyDirectoryPath != null && readyIds.contains(modelId);
    return TranscriptionModelState(
      modelId: modelId,
      status: ready
          ? TranscriptionModelStatus.ready
          : TranscriptionModelStatus.notDownloaded,
      downloadedBytes: ready ? model?.bytes ?? 0 : 0,
      totalBytes: model?.bytes ?? 0,
    );
  }

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  bool isReady(String modelId) => stateFor(modelId).isReady;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async =>
      readyDirectoryPath == null ? null : Directory(readyDirectoryPath!);
}

class _LocalEngineEnv {
  _LocalEngineEnv({
    required this.tempDir,
    required this.service,
    required this.rig,
    required this.httpClient,
  });

  final Directory tempDir;
  final AsrService service;
  final _EngineRig rig;
  final _ObservingHttpClient httpClient;

  Future<void> dispose() async {
    await service.dispose();
    await rig.engine.dispose();
    for (final process in rig.processes) {
      process.finish(-15);
    }
    httpClient.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<_LocalEngineEnv> _bootLocalEngine({
  required int enginePort,
  required int chunkSeconds,
  int? localEngineWholeFileMaxBytes,
}) async {
  final tempDir = await Directory.systemTemp.createTemp(
    'anker_metrics_engine_',
  );
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final store = AsrProfileStore(
    fileResolver: () async =>
        File(p.join(tempDir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'asr_settings.json')),
  );
  final profile = AsrProfile(
    id: AsrLocalEngineOptions.profileId,
    label: 'Local engine',
    provider: AsrProviderIds.inference,
    mode: AsrMode.batch,
    language: '',
    chunkSeconds: chunkSeconds,
    options: <String, Object?>{
      AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
      AsrLocalEngineOptions.optionModelId:
          TranscriptionModelCatalog.defaultModelId,
      AsrLocalEngineOptions.optionIdleTimeoutSeconds:
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
    },
  );
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final rig = _EngineRig(port: enginePort);
  final modelStore = _FakeModelStore(readyDirectoryPath: _fakeModelDirectory);
  final journal = const AsrSecretSaveJournal();
  final httpClient = _ObservingHttpClient();
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: MemoryAsrSecretBundleStore(),
    saveJournal: journal,
    pcmPort: 0,
    retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    logSink: (_) {},
    transcriptionEngineService: rig.engine,
    transcriptionModelStore: modelStore,
    localEngineWholeFileMaxBytes:
        localEngineWholeFileMaxBytes ??
        AsrService.defaultLocalEngineWholeFileMaxBytes,
    httpClient: httpClient,
  );
  return _LocalEngineEnv(
    tempDir: tempDir,
    service: service,
    rig: rig,
    httpClient: httpClient,
  );
}

class _CloudEnv {
  _CloudEnv({
    required this.tempDir,
    required this.service,
    required this.httpClient,
  });

  final Directory tempDir;
  final AsrService service;
  final _ObservingHttpClient httpClient;

  Future<void> dispose() async {
    await service.dispose();
    httpClient.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<_CloudEnv> _bootCloud({
  required AsrProfile profile,
  required AsrSecretBundle secret,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_metrics_cloud_');
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final store = AsrProfileStore(
    fileResolver: () async =>
        File(p.join(tempDir.path, 'profiles_${profile.id}.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'legacy_${profile.id}.json')),
  );
  final memory = MemoryAsrSecretBundleStore();
  await memory.write(secret);
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final journal = const AsrSecretSaveJournal();
  final httpClient = _ObservingHttpClient();
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: httpClient,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: memory,
    saveJournal: journal,
    pcmPort: 0,
    retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    logSink: (_) {},
  );
  return _CloudEnv(
    tempDir: tempDir,
    service: service,
    httpClient: httpClient,
  );
}

AsrProfile _localEngineSeamProfile(String baseUrl) => AsrProfile(
  id: AsrLocalEngineOptions.profileId,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  baseUrl: baseUrl,
  mode: AsrMode.batch,
  language: '',
  chunkSeconds: 30,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId: TranscriptionModelCatalog.defaultModelId,
  },
);

// ── Bounded run harness ────────────────────────────────────────────────────

class _RunResult {
  _RunResult({
    required this.text,
    required this.error,
    required this.notices,
    required this.progress,
    required this.segments,
    required this.maxMainGapMs,
    required this.elapsedMs,
    required this.maxRssDeltaBytes,
  });

  final String text;
  final Object? error;
  final List<String> notices;
  final List<double> progress;
  final List<TranscriptSegment> segments;
  final double maxMainGapMs;
  final int elapsedMs;
  final int maxRssDeltaBytes;
}

Future<_RunResult> _runBounded({
  required AsrService service,
  required String path,
  bool Function()? isCancelled,
}) async {
  final open = await service.openLocalTranscription();
  expect(
    open.isReady,
    isTrue,
    reason: 'local transcription client unavailable: ${open.unavailableReason}',
  );
  final client = open.client!;
  expect(
    client.supportsBoundedPcm,
    isTrue,
    reason: 'profile client must expose bounded transcription',
  );
  final notices = <String>[];
  final progress = <double>[];
  final segments = <TranscriptSegment>[];
  final rssBefore = ProcessInfo.currentRss;
  final probe = _GapProbe()..start();
  final stopwatch = Stopwatch()..start();
  var text = '';
  Object? caught;
  try {
    Future<String> run(LocalPcm16File file, AsrLocalPcmCallbacks callbacks) =>
        client.transcribeBounded(
          file,
          AsrLocalPcmCallbacks(
            onProgress: callbacks.onProgress,
            isCancelled: callbacks.isCancelled,
            verifyUnchanged: callbacks.verifyUnchanged,
            onNotice: callbacks.onNotice,
            onSegments: (List<TranscriptSegment> value) =>
                segments.addAll(value),
          ),
        );
    final BoundedPcmRun boundedRun = run;
    text = await const LocalTranscriptionService().transcribeBounded(
      path: path,
      run: boundedRun,
      onProgress: (chunks, fraction) => progress.add(fraction),
      isCancelled: isCancelled ?? () => false,
      onNotice: notices.add,
    );
  } catch (error) {
    caught = error;
  } finally {
    stopwatch.stop();
    probe.stop();
  }
  final rssAfter = ProcessInfo.currentRss;
  return _RunResult(
    text: text,
    error: caught,
    notices: notices,
    progress: progress,
    segments: segments,
    maxMainGapMs: probe.maxGapMs,
    elapsedMs: stopwatch.elapsedMilliseconds,
    maxRssDeltaBytes: rssAfter > rssBefore ? rssAfter - rssBefore : 0,
  );
}

void _expectProgress(List<double> progress, {required String reason}) {
  expect(progress, isNotEmpty, reason: '$reason: progress was never reported');
  expect(progress.first, 0.0, reason: '$reason: first progress');
  expect(progress.last, 1.0, reason: '$reason: last progress');
  for (var i = 1; i < progress.length; i++) {
    expect(
      progress[i],
      greaterThanOrEqualTo(progress[i - 1]),
      reason: '$reason: progress must be monotonic at index $i',
    );
  }
}

void _printMetrics({
  required String name,
  required String minutes,
  required _RunResult run,
  required int peakChunkBytes,
  required int peakSegmentBytes,
  required int segmentCapBytes,
  required String cancelLatencyMs,
  required int requests,
  required int bodyBytes,
  required String offsetsEqualBaseline,
  required String bytesEqualSyncBuild,
  String bodyNextPeakBytes = 'n/a',
}) {
  print(
    'case=$name minutes=$minutes '
    'maxMainGapMs=${run.maxMainGapMs.toStringAsFixed(3)} '
    'peakChunkBytes=$peakChunkBytes peakSegmentBytes=$peakSegmentBytes '
    'segmentCapBytes=$segmentCapBytes cancelLatencyMs=$cancelLatencyMs '
    'requests=$requests bodyBytes=$bodyBytes '
    'offsetsEqualBaseline=$offsetsEqualBaseline '
    'bytesEqualSyncBuild=$bytesEqualSyncBuild '
    'maxRssDeltaBytes=${run.maxRssDeltaBytes} '
    'elapsedMs=${run.elapsedMs} bodyNextPeakBytes=$bodyNextPeakBytes',
  );
}

// ── Bounded seam measurements ──────────────────────────────────────────────

class _SourceSeam {
  _SourceSeam({
    required this.inputBytes,
    required this.pcmBytes,
    required this.pcmDigest,
    required this.wavDigest,
    required this.peakSourceChunkBytes,
    required this.sourceChunks,
  });

  final int inputBytes;
  final int pcmBytes;
  final int pcmDigest;
  final int wavDigest;
  final int peakSourceChunkBytes;
  final int sourceChunks;
}

Future<_SourceSeam> _measureSourceSeam({
  required String path,
  required int expectedPcmBytes,
  required int sampleRate,
}) async {
  final file = await LocalPcm16File.open(path);
  expect(file.path, path);
  expect(file.isEmptyAudio, isFalse);
  expect(file.sampleRate, sampleRate);
  expect(file.knownPcm16Bytes, expectedPcmBytes);
  expect(await file.pcm16Bytes(), expectedPcmBytes);
  final source = await file.open();
  final period = sampleRate == 16000 ? _syntheticPeriod(sampleRate) : null;
  var peak = 0;
  var chunks = 0;
  var total = 0;
  var pcmDigest = _fnvOffset;
  var wavDigest = _foldHash(_fnvOffset, buildWav16kHeader(expectedPcmBytes));
  try {
    while (true) {
      final chunk = await source.read(maxBytes: _maxStreamChunkBytes);
      if (chunk == null) break;
      expect(chunk.length, lessThanOrEqualTo(_maxStreamChunkBytes));
      expect(chunk.length.isEven, isTrue);
      peak = math.max(peak, chunk.length);
      chunks++;
      if (period != null) {
        var idx = total % period.length;
        for (var i = 0; i < chunk.length; i++) {
          if (chunk[i] != period[idx]) {
            fail('source PCM differs from the synthetic 16 kHz pattern');
          }
          idx++;
          if (idx == period.length) idx = 0;
        }
      }
      pcmDigest = _foldHash(pcmDigest, chunk);
      wavDigest = _foldHash(wavDigest, chunk);
      total += chunk.length;
    }
    expect(source.consumedBytes, source.inputBytes);
    expect(source.fraction, closeTo(1.0, 1e-9));
    await source.verifyUnchanged();
  } finally {
    await source.close();
  }
  expect(total, expectedPcmBytes);
  expect(file.inputBytes, greaterThanOrEqualTo(expectedPcmBytes));
  return _SourceSeam(
    inputBytes: source.inputBytes,
    pcmBytes: total,
    pcmDigest: pcmDigest,
    wavDigest: wavDigest,
    peakSourceChunkBytes: peak,
    sourceChunks: chunks,
  );
}

String? _boundaryOf(String? contentType) {
  if (contentType == null) return null;
  final match = RegExp(r'boundary=([^;]+)').firstMatch(contentType);
  if (match == null) return null;
  var value = match.group(1)!.trim();
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    value = value.substring(1, value.length - 1);
  }
  return value;
}

class _StreamingBodySeam {
  _StreamingBodySeam({
    required this.contentLength,
    required this.totalBytes,
    required this.peakChunkBytes,
    required this.boundary,
  });

  final int contentLength;
  final int totalBytes;
  final int peakChunkBytes;
  final String boundary;
}

Future<_StreamingBodySeam> _measureStreamingBodySeam({
  required String path,
  required AsrProfile profile,
  required int wavDataBytes,
}) async {
  final file = await LocalPcm16File.open(path);
  final request = const AsrInferenceAdapter().buildStreamingBatch(
    profile,
    const AsrSecretBundle(),
    file: file,
    wavDataBytes: wavDataBytes,
  );
  final body = request.streamingBody;
  expect(body, isNotNull, reason: 'buildStreamingBatch must stream the WAV');
  expect(
    request.bodyBytes,
    isEmpty,
    reason: 'a streaming request carries no body bytes',
  );
  expect(request.contentLength, body!.contentLength);
  final boundary = _boundaryOf(request.contentType);
  expect(boundary, isNotNull, reason: 'contentType must carry a boundary');
  expect(boundary!.length, 46, reason: 'fixed-length boundary');
  expect(
    RegExp(r'^----anker-asr-[0-9a-fA-F]{32}$').hasMatch(boundary),
    isTrue,
    reason: 'boundary shape ----anker-asr-<32 hex>',
  );
  final attempt = await body.open();
  var peak = 0;
  var total = 0;
  try {
    while (true) {
      final chunk = await attempt.next();
      if (chunk == null || chunk.isEmpty) break;
      peak = math.max(peak, chunk.length);
      total += chunk.length;
    }
  } finally {
    await attempt.close();
  }
  expect(total, body.contentLength);
  return _StreamingBodySeam(
    contentLength: body.contentLength,
    totalBytes: total,
    peakChunkBytes: peak,
    boundary: boundary,
  );
}

class _ChunkerSeam {
  _ChunkerSeam({
    required this.chunkLengths,
    required this.peakSegmentBytes,
    required this.completedBytes,
    required this.digest,
  });

  final List<int> chunkLengths;
  final int peakSegmentBytes;
  final int completedBytes;
  final int digest;
}

Future<_ChunkerSeam> _measureFixedChunkerSeam({
  required String path,
  required int chunkBytes,
  required int expectedPcmBytes,
  required Uint8List period,
}) async {
  final file = await LocalPcm16File.open(path);
  expect(await file.pcm16Bytes(), expectedPcmBytes);
  final source = await file.open();
  final chunker = Pcm16FixedChunker(source, chunkBytes: chunkBytes);
  final lengths = <int>[];
  var peak = 0;
  var total = 0;
  var digest = _fnvOffset;
  try {
    while (true) {
      final chunk = await chunker.nextChunk();
      if (chunk == null || chunk.isEmpty) break;
      lengths.add(chunk.length);
      peak = math.max(peak, chunk.length);
      var idx = total % period.length;
      for (var i = 0; i < chunk.length; i++) {
        if (chunk[i] != period[idx]) {
          fail('chunker chunk differs from the synthetic pattern');
        }
        idx++;
        if (idx == period.length) idx = 0;
      }
      digest = _foldHash(digest, chunk);
      total += chunk.length;
    }
    expect(chunker.completedBytes, expectedPcmBytes);
  } finally {
    await source.close();
  }
  expect(total, expectedPcmBytes);
  return _ChunkerSeam(
    chunkLengths: lengths,
    peakSegmentBytes: peak,
    completedBytes: total,
    digest: digest,
  );
}

class _SegmenterSeam {
  _SegmenterSeam({
    required this.lengths,
    required this.peakSegmentBytes,
    required this.completedBytes,
    required this.digest,
  });

  final List<int> lengths;
  final int peakSegmentBytes;
  final int completedBytes;
  final int digest;
}

Future<_SegmenterSeam> _measureSegmenterSeam({
  required String path,
  required int maxSeconds,
  required int lookbackSeconds,
  required int frameBytes,
  required int expectedPcmBytes,
  required List<int> expectedLengths,
  required Uint8List period,
}) async {
  final file = await LocalPcm16File.open(path);
  expect(await file.pcm16Bytes(), expectedPcmBytes);
  final source = await file.open();
  final segmenter = Pcm16BoundedSegmenter(
    source,
    maxSeconds: maxSeconds,
    lookbackSeconds: lookbackSeconds,
    frameBytes: frameBytes,
    silenceThresholdRms: 350,
  );
  final lengths = <int>[];
  var peak = 0;
  var total = 0;
  var digest = _fnvOffset;
  try {
    while (true) {
      final segment = await segmenter.nextSegment();
      if (segment == null || segment.isEmpty) break;
      lengths.add(segment.length);
      peak = math.max(peak, segment.length);
      var idx = total % period.length;
      for (var i = 0; i < segment.length; i++) {
        if (segment[i] != period[idx]) {
          fail('segmenter segment differs from the synthetic pattern');
        }
        idx++;
        if (idx == period.length) idx = 0;
      }
      digest = _foldHash(digest, segment);
      total += segment.length;
    }
    expect(segmenter.completedBytes, expectedPcmBytes);
  } finally {
    await source.close();
  }
  expect(lengths, expectedLengths);
  expect(total, expectedPcmBytes);
  return _SegmenterSeam(
    lengths: lengths,
    peakSegmentBytes: peak,
    completedBytes: total,
    digest: digest,
  );
}

// ── WebSocket fakes for the streamed cloud providers ───────────────────────

class _IatSessionSummary {
  _IatSessionSummary({
    required this.audioFrames,
    required this.audioBytes,
    required this.nonZeroBytes,
    required this.aligned,
    required this.digest,
  });

  final int audioFrames;
  final int audioBytes;
  final int nonZeroBytes;
  final bool aligned;
  final int digest;
}

_IatSessionSummary _summarizeIatSession(
  FakeCloudWsConnection connection, {
  int seed = _fnvOffset,
}) {
  var frames = 0;
  var bytes = 0;
  var nonZero = 0;
  var aligned = true;
  var digest = seed;
  for (final raw in connection.messages) {
    if (raw is! String) continue;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) continue;
    final data = decoded['data'];
    if (data is! Map) continue;
    if (data['status'] != 0 && data['status'] != 1) continue;
    final audio = data['audio'];
    if (audio is! String) continue;
    final pcm = base64.decode(audio);
    frames++;
    bytes += pcm.length;
    if (pcm.length != 1280) aligned = false;
    digest = _foldHash(digest, pcm);
    for (final b in pcm) {
      if (b != 0) nonZero++;
    }
  }
  return _IatSessionSummary(
    audioFrames: frames,
    audioBytes: bytes,
    nonZeroBytes: nonZero,
    aligned: aligned,
    digest: digest,
  );
}

Future<FakeCloudWsServer> _startIatServer() =>
    FakeCloudWsServer.start((connection) {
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
                      <String, Object?>{'w': 'seg[${connection.index}]'},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });

Uint8List _doubaoServerFrame({
  required Map<String, Object?> payload,
  int messageType = DoubaoMessageType.serverFullResponse,
  int flags = DoubaoFlags.posSequence,
  int? sequence,
}) {
  final body = gzip.encode(utf8.encode(jsonEncode(payload)));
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
    required this.isLast,
    required this.audio,
  });

  final bool isLast;
  final Uint8List audio;
}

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
        isLast: header.flags & DoubaoFlags.negSequence != 0,
        audio: audio,
      ),
    );
  }
  return frames;
}

class _DoubaoSessionSummary {
  _DoubaoSessionSummary({
    required this.audioFrames,
    required this.audioBytes,
    required this.lastFrames,
    required this.lastAudioBytes,
    required this.unalignedFrames,
    required this.digest,
  });

  final int audioFrames;
  final int audioBytes;
  final int lastFrames;
  final int lastAudioBytes;
  final int unalignedFrames;
  final int digest;
}

_DoubaoSessionSummary _summarizeDoubaoSession(
  FakeCloudWsConnection connection, {
  int seed = _fnvOffset,
}) {
  var audioFrames = 0;
  var audioBytes = 0;
  var lastFrames = 0;
  var lastAudioBytes = 0;
  var unaligned = 0;
  var digest = seed;
  for (final frame in _doubaoClientFrames(connection)) {
    if (frame.isLast) {
      lastFrames++;
      lastAudioBytes += frame.audio.length;
      continue;
    }
    audioFrames++;
    audioBytes += frame.audio.length;
    if (frame.audio.length != 6400) unaligned++;
    digest = _foldHash(digest, frame.audio);
  }
  return _DoubaoSessionSummary(
    audioFrames: audioFrames,
    audioBytes: audioBytes,
    lastFrames: lastFrames,
    lastAudioBytes: lastAudioBytes,
    unalignedFrames: unaligned,
    digest: digest,
  );
}

Future<FakeCloudWsServer> _startDoubaoServer() =>
    FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! List<int>) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        if (bytes.length < 4) return;
        final header = DoubaoHeader.parse(bytes);
        if (header.messageType == DoubaoMessageType.clientFullRequest) return;
        if ((header.flags & DoubaoFlags.negSequence) != 0) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
              sequence: 99,
              payload: <String, Object?>{
                'result': <String, Object?>{
                  'text': 'seg[${connection.index}]',
                },
              },
            ),
          );
        }
      });
    });

// ── Shared case runners ────────────────────────────────────────────────────

Future<void> _runLocalEngineStreamingCase({
  required String name,
  required int minutes,
  required int sampleRate,
}) async {
  final seconds = minutes * 60;
  final expectedPcm = _expectedPcm16Bytes(sampleRate, seconds);
  final scratch = await _tempScratch('anker_metrics_stream_');
  final fileId =
      5000 + minutes * 10 + (sampleRate == 48000 ? 1 : 0);
  final path = await _writeSyntheticWav(
    scratch,
    fileId,
    seconds: seconds,
    sampleRate: sampleRate,
  );
  final server = await _MetricsHttpServer.start(
    pcmPeriod: sampleRate == 16000 ? _syntheticPeriod(sampleRate) : null,
    jsonFor: (index, record) => <String, Object?>{
      'text': 'ok',
      'segments': <Object?>[
        <String, Object?>{'start_ms': 0, 'end_ms': 1000, 'text': 'ok'},
      ],
    },
  );
  addTearDown(server.close);
  final env = await _bootLocalEngine(enginePort: server.port, chunkSeconds: 30);
  addTearDown(env.dispose);

  final run = await _runBounded(service: env.service, path: path);
  expect(run.error, isNull, reason: '$name: bounded run failed: ${run.error}');
  expect(run.text, 'ok');
  expect(run.notices, isEmpty);
  _expectProgress(run.progress, reason: name);
  expect(run.segments, hasLength(1));
  expect(run.segments.single.startMs, 0);
  expect(run.segments.single.endMs, 1000);
  expect(run.segments.single.text, 'ok');

  expect(env.httpClient.requests, hasLength(1));
  final observed = env.httpClient.requests.single;
  expect(observed.method, 'POST');
  expect(observed.path, '/inference');
  expect(observed.hasStreamingBody, isTrue, reason: '$name: must stream');
  expect(observed.bodyBytesLength, 0);
  expect(observed.streamingBodyContentLength, observed.contentLength);

  expect(server.records, hasLength(1));
  final record = server.records.single;
  expect(record.declaredContentLength, observed.contentLength);
  expect(record.receivedBytes, record.declaredContentLength);
  expect(record.transferEncoding, isNull, reason: '$name: no chunked body');
  expect(record.headers['authorization'], isNull);
  expect(record.headers['x-d3200-token'], _localEngineToken);
  expect(record.boundary, isNotNull);
  expect(record.boundary!.length, 46);
  expect(
    RegExp(r'^----anker-asr-[0-9a-fA-F]{32}$').hasMatch(record.boundary!),
    isTrue,
  );
  expect(record.multipartOk, isTrue, reason: '$name: multipart parse');
  expect(record.fields.keys.toSet(), <String>{
    'response_format',
    'timestamps',
  });
  expect(record.fields['response_format'], 'json');
  expect(record.fields['timestamps'], '1');
  expect(record.wavHeaderBytes, buildWav16kHeader(expectedPcm));
  expect(record.wavDataLength, expectedPcm);
  expect(record.pcmBytes, expectedPcm);

  final seam = await _measureSourceSeam(
    path: path,
    expectedPcmBytes: expectedPcm,
    sampleRate: sampleRate,
  );
  expect(seam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));
  expect(record.pcmDigest, seam.pcmDigest);
  expect(record.wavDigest, seam.wavDigest);
  if (sampleRate == 16000) {
    expect(record.patternChecked, isTrue);
    expect(record.pcmMatchesPattern, isTrue);
  }

  final bodySeam = await _measureStreamingBodySeam(
    path: path,
    profile: _localEngineSeamProfile(server.baseUrl),
    wavDataBytes: expectedPcm,
  );
  expect(bodySeam.contentLength, observed.contentLength);
  expect(bodySeam.contentLength, record.declaredContentLength);
  expect(
    bodySeam.peakChunkBytes,
    lessThanOrEqualTo(_maxStreamChunkBytes + 1024),
    reason: '$name: body next() chunk bound',
  );
  if (sampleRate == 16000 && expectedPcm <= 10 * 1024 * 1024) {
    final expectedWav = buildWav16k(
      _patternBytes(expectedPcm, _syntheticPeriod(16000)),
    );
    expect(
      _foldHash(_fnvOffset, expectedWav),
      record.wavDigest,
      reason: '$name: streamed WAV must equal buildWav16k bytes',
    );
  }

  _printMetrics(
    name: name,
    minutes: '$minutes',
    run: run,
    peakChunkBytes: seam.peakSourceChunkBytes,
    peakSegmentBytes: 0,
    segmentCapBytes: 0,
    cancelLatencyMs: 'n/a',
    requests: server.records.length,
    bodyBytes: record.receivedBytes,
    offsetsEqualBaseline: 'n/a',
    bytesEqualSyncBuild: 'true',
    bodyNextPeakBytes: '${bodySeam.peakChunkBytes}',
  );
}

Future<void> _runOpenAiCase({required int chunkSeconds}) async {
  const minutes = 30;
  const seconds = minutes * 60;
  const expectedPcm = seconds * 32000;
  final chunkBytes = chunkSeconds * 32000;
  final requestCount = expectedPcm ~/ chunkBytes;
  final name = 'openai-${chunkSeconds}s-chunks-30m-16k';
  final period = _syntheticPeriod(16000);
  final scratch = await _tempScratch('anker_metrics_openai_');
  final path = await _writeSyntheticWav(
    scratch,
    5300 + chunkSeconds,
    seconds: seconds,
    sampleRate: 16000,
  );
  final server = await _MetricsHttpServer.start(
    pcmPeriod: period,
    pcmBaseOffset: (record) => record.index * chunkBytes,
    jsonFor: (index, record) => <String, Object?>{'text': 'c[$index]'},
  );
  addTearDown(server.close);
  final env = await _bootCloud(
    profile: AsrProfile(
      id: 'p_metrics_openai_$chunkSeconds',
      label: 'OpenAI metrics',
      provider: AsrProviderIds.openAi,
      baseUrl: server.baseUrl,
      model: 'model-metrics',
      timeoutMs: 15000,
      chunkSeconds: chunkSeconds,
      options: const <String, Object?>{'fieldProfile': 'minimal'},
      secretRef: 'memory:p_metrics_openai_$chunkSeconds',
    ),
    secret: const AsrSecretBundle(apiKey: 'sk-metrics-key'),
  );
  addTearDown(env.dispose);

  final run = await _runBounded(service: env.service, path: path);
  expect(run.error, isNull, reason: '$name: bounded run failed: ${run.error}');
  expect(run.notices, isEmpty);
  expect(run.segments, isEmpty);
  _expectProgress(run.progress, reason: name);
  final expectedText = [
    for (var i = 0; i < requestCount; i++) 'c[$i]',
  ].join();
  expect(run.text, expectedText);

  expect(env.httpClient.requests, hasLength(requestCount));
  final records = server.records;
  expect(records, hasLength(requestCount));
  for (var i = 0; i < requestCount; i++) {
    final observed = env.httpClient.requests[i];
    expect(observed.method, 'POST');
    expect(observed.path, '/v1/audio/transcriptions');
    expect(observed.hasStreamingBody, isFalse);
    expect(observed.bodyBytesLength, greaterThan(0));
    expect(observed.bodyBytesLength, observed.contentLength);
    final record = records[i];
    expect(record.declaredContentLength, observed.contentLength);
    expect(record.receivedBytes, record.declaredContentLength);
    expect(record.transferEncoding, isNull);
    expect(record.headers['authorization'], 'Bearer sk-metrics-key');
    expect(record.multipartOk, isTrue, reason: '$name: chunk $i multipart');
    expect(record.boundary, isNotNull);
    expect(record.boundary!.length, 46);
    expect(record.fields, <String, String>{'model': 'model-metrics'});
    final header = buildWav16kHeader(chunkBytes);
    expect(record.wavHeaderBytes, header);
    expect(record.wavDataLength, chunkBytes);
    expect(record.pcmBytes, chunkBytes);
    expect(
      record.pcmMatchesPattern,
      isTrue,
      reason: '$name: chunk $i PCM differs from the synthetic pattern',
    );
    expect(
      record.wavDigest,
      _expectedWavDigest(period, i * chunkBytes, chunkBytes, header),
      reason: '$name: chunk $i WAV differs from buildWav16k bytes',
    );
  }

  final sourceSeam = await _measureSourceSeam(
    path: path,
    expectedPcmBytes: expectedPcm,
    sampleRate: 16000,
  );
  final chunkerSeam = await _measureFixedChunkerSeam(
    path: path,
    chunkBytes: chunkBytes,
    expectedPcmBytes: expectedPcm,
    period: period,
  );
  expect(chunkerSeam.chunkLengths, hasLength(requestCount));
  expect(chunkerSeam.peakSegmentBytes, chunkBytes);
  expect(chunkerSeam.peakSegmentBytes, lessThanOrEqualTo(1920000));
  expect(chunkerSeam.completedBytes, expectedPcm);
  expect(
    chunkBytes > _mainThreadPackagingBudgetBytes,
    chunkSeconds > 16,
    reason: 'chunks above the main-thread budget use the isolate path',
  );

  _printMetrics(
    name: name,
    minutes: '$minutes',
    run: run,
    peakChunkBytes: sourceSeam.peakSourceChunkBytes,
    peakSegmentBytes: chunkerSeam.peakSegmentBytes,
    segmentCapBytes: chunkBytes,
    cancelLatencyMs: 'n/a',
    requests: records.length,
    bodyBytes: records.fold<int>(0, (sum, r) => sum + r.receivedBytes),
    offsetsEqualBaseline: 'n/a',
    bytesEqualSyncBuild: 'true',
  );
}

// ── Tests ──────────────────────────────────────────────────────────────────

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_multipart_metrics_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test(
    'local-engine-streaming-5m-16k',
    timeout: const Timeout(Duration(minutes: 2)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-5m-16k',
      minutes: 5,
      sampleRate: 16000,
    ),
  );

  test(
    'local-engine-streaming-30m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-30m-16k',
      minutes: 30,
      sampleRate: 16000,
    ),
  );

  test(
    'local-engine-streaming-120m-16k',
    timeout: const Timeout(Duration(minutes: 5)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-120m-16k',
      minutes: 120,
      sampleRate: 16000,
    ),
  );

  test(
    'local-engine-streaming-5m-48k',
    timeout: const Timeout(Duration(minutes: 2)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-5m-48k',
      minutes: 5,
      sampleRate: 48000,
    ),
  );

  test(
    'local-engine-streaming-30m-48k',
    timeout: const Timeout(Duration(minutes: 3)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-30m-48k',
      minutes: 30,
      sampleRate: 48000,
    ),
  );

  test(
    'local-engine-streaming-120m-48k',
    timeout: const Timeout(Duration(minutes: 5)),
    () => _runLocalEngineStreamingCase(
      name: 'local-engine-streaming-120m-48k',
      minutes: 120,
      sampleRate: 48000,
    ),
  );

  test(
    'local-engine-chunked-30m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      const minutes = 30;
      const seconds = minutes * 60;
      const chunkSeconds = 30;
      const chunkBytes = chunkSeconds * 32000;
      const expectedPcm = seconds * 32000;
      const requestCount = expectedPcm ~/ chunkBytes;
      const name = 'local-engine-chunked-30m-16k';
      final period = _syntheticPeriod(16000);
      final scratch = await _tempScratch('anker_metrics_chunked_');
      final path = await _writeSyntheticWav(
        scratch,
        5201,
        seconds: seconds,
        sampleRate: 16000,
      );
      final server = await _MetricsHttpServer.start(
        pcmPeriod: period,
        pcmBaseOffset: (record) => record.index * chunkBytes,
        jsonFor: (index, record) => <String, Object?>{
          'text': 'c[$index]',
          'segments': <Object?>[
            <String, Object?>{
              'start_ms': 0,
              'end_ms': 1000,
              'text': 'c[$index]',
            },
          ],
        },
      );
      addTearDown(server.close);
      final env = await _bootLocalEngine(
        enginePort: server.port,
        chunkSeconds: chunkSeconds,
        localEngineWholeFileMaxBytes: 1000,
      );
      addTearDown(env.dispose);

      final run = await _runBounded(service: env.service, path: path);
      expect(
        run.error,
        isNull,
        reason: '$name: chunked run failed: ${run.error}',
      );
      expect(run.notices, isEmpty);
      _expectProgress(run.progress, reason: name);
      expect(
        run.text,
        [for (var i = 0; i < requestCount; i++) 'c[$i]'].join(),
      );

      expect(env.httpClient.requests, hasLength(requestCount));
      final records = server.records;
      expect(records, hasLength(requestCount));
      final expectedStarts = <int>[];
      final expectedEnds = <int>[];
      for (var i = 0; i < requestCount; i++) {
        final observed = env.httpClient.requests[i];
        expect(observed.method, 'POST');
        expect(observed.path, '/inference');
        expect(observed.hasStreamingBody, isFalse);
        expect(observed.bodyBytesLength, greaterThan(0));
        expect(observed.bodyBytesLength, observed.contentLength);
        final record = records[i];
        expect(record.declaredContentLength, observed.contentLength);
        expect(record.receivedBytes, record.declaredContentLength);
        expect(record.transferEncoding, isNull);
        expect(record.headers['x-d3200-token'], _localEngineToken);
        expect(record.multipartOk, isTrue, reason: '$name: chunk $i multipart');
        expect(record.boundary, isNotNull);
        expect(record.boundary!.length, 46);
        expect(
          RegExp(r'^----anker-asr-[0-9a-fA-F]{32}$').hasMatch(record.boundary!),
          isTrue,
        );
        expect(record.fields.keys.toSet(), <String>{
          'response_format',
          'timestamps',
        });
        expect(record.fields['response_format'], 'json');
        expect(record.fields['timestamps'], '1');
        final header = buildWav16kHeader(chunkBytes);
        expect(record.wavHeaderBytes, header);
        expect(record.wavDataLength, chunkBytes);
        expect(record.pcmBytes, chunkBytes);
        expect(
          record.patternChecked,
          isTrue,
          reason: '$name: chunk $i pattern check',
        );
        expect(
          record.pcmMatchesPattern,
          isTrue,
          reason: '$name: chunk $i PCM differs from the synthetic pattern',
        );
        expect(
          record.wavDigest,
          _expectedWavDigest(period, i * chunkBytes, chunkBytes, header),
          reason: '$name: chunk $i WAV differs from buildWav16k bytes',
        );
        expect(
          record.receivedBytes,
          lessThanOrEqualTo(1920000 + 2048),
          reason: '$name: chunk $i wire body bound',
        );
        final offsetMs = (i * chunkBytes * 1000) ~/ 32000;
        expectedStarts.add(offsetMs);
        expectedEnds.add(offsetMs + 1000);
      }

      expect(run.segments, hasLength(requestCount));
      expect(
        run.segments.map((segment) => segment.startMs).toList(),
        expectedStarts,
        reason: '$name: merged segment starts',
      );
      expect(
        run.segments.map((segment) => segment.endMs).toList(),
        expectedEnds,
        reason: '$name: merged segment ends',
      );
      expect(
        run.segments.map((segment) => segment.text).toList(),
        [for (var i = 0; i < requestCount; i++) 'c[$i]'],
      );
      final collectedStarts = run.segments
          .map((segment) => segment.startMs)
          .toList();
      final collectedEnds = run.segments
          .map((segment) => segment.endMs)
          .toList();
      final baselineStarts = <int>[
        for (var i = 0; i < requestCount; i++) (i * chunkBytes * 1000) ~/ 32000,
      ];
      final baselineEnds = <int>[
        for (final start in baselineStarts) start + 1000,
      ];
      final startsMatchFormula =
          _intListEquals(collectedStarts, baselineStarts) &&
          _intListEquals(collectedEnds, baselineEnds);

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));
      final chunkerSeam = await _measureFixedChunkerSeam(
        path: path,
        chunkBytes: chunkBytes,
        expectedPcmBytes: expectedPcm,
        period: period,
      );
      expect(chunkerSeam.chunkLengths, hasLength(requestCount));
      expect(chunkerSeam.peakSegmentBytes, chunkBytes);
      expect(chunkerSeam.peakSegmentBytes, lessThanOrEqualTo(1920000));
      expect(chunkerSeam.completedBytes, expectedPcm);

      _printMetrics(
        name: name,
        minutes: '$minutes',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: chunkerSeam.peakSegmentBytes,
        segmentCapBytes: chunkBytes,
        cancelLatencyMs: 'n/a',
        requests: records.length,
        bodyBytes: records.fold<int>(0, (sum, r) => sum + r.receivedBytes),
        offsetsEqualBaseline: '$startsMatchFormula',
        bytesEqualSyncBuild: 'true',
      );
    },
  );

  test(
    'local-engine-chunked-offsets-65s-16k',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      const seconds = 65;
      const chunkSeconds = 30;
      const chunkBytes = chunkSeconds * 32000;
      const expectedPcm = seconds * 32000;
      const name = 'local-engine-chunked-offsets-65s-16k';
      final expectedLengths = <int>[
        chunkBytes,
        chunkBytes,
        expectedPcm - 2 * chunkBytes,
      ];
      final offsets = <int>[
        0,
        expectedLengths[0],
        expectedLengths[0] + expectedLengths[1],
      ];
      final period = _syntheticPeriod(16000);
      final scratch = await _tempScratch('anker_metrics_offsets_');
      final path = await _writeSyntheticWav(
        scratch,
        5211,
        seconds: seconds,
        sampleRate: 16000,
      );
      final server = await _MetricsHttpServer.start(
        pcmPeriod: period,
        pcmBaseOffset: (record) => offsets[record.index],
        jsonFor: (index, record) => <String, Object?>{
          'text': 'c[$index]',
          'segments': <Object?>[
            <String, Object?>{
              'start_ms': 0,
              'end_ms': 1000,
              'text': 'c[$index]',
            },
          ],
        },
      );
      addTearDown(server.close);
      final env = await _bootLocalEngine(
        enginePort: server.port,
        chunkSeconds: chunkSeconds,
        localEngineWholeFileMaxBytes: 1000,
      );
      addTearDown(env.dispose);

      // The synchronous in-memory builder stays available and equals the
      // explicit boundary rebuild used by the bounded chunks.
      final smallPcm = _patternBytes(32000, period);
      const adapter = AsrInferenceAdapter();
      final syncProfile = _localEngineSeamProfile(server.baseUrl);
      final syncBatch = adapter.buildBatch(
        syncProfile,
        const AsrSecretBundle(),
        wav16k: buildWav16k(smallPcm),
      );
      expect(syncBatch.streamingBody, isNull);
      expect(syncBatch.bodyBytes.length, syncBatch.contentLength);
      expect(syncBatch.contentLength, greaterThan(smallPcm.length));
      final syncBoundary = _boundaryOf(syncBatch.contentType);
      expect(syncBoundary, isNotNull);
      final rebuilt = adapter.buildBatchFromMultipart(
        syncProfile,
        const AsrSecretBundle(),
        boundary: syncBoundary!,
        bodyBytes: syncBatch.bodyBytes,
      );
      expect(rebuilt.streamingBody, isNull);
      expect(rebuilt.uri, syncBatch.uri);
      expect(rebuilt.headers, syncBatch.headers);
      expect(rebuilt.contentType, syncBatch.contentType);
      expect(rebuilt.contentLength, syncBatch.contentLength);
      expect(_bytesEqual(rebuilt.bodyBytes, syncBatch.bodyBytes), isTrue);

      final run = await _runBounded(service: env.service, path: path);
      expect(run.error, isNull, reason: '$name: run failed: ${run.error}');
      expect(run.notices, isEmpty);
      _expectProgress(run.progress, reason: name);
      expect(run.text, 'c[0]c[1]c[2]');

      expect(env.httpClient.requests, hasLength(3));
      final records = server.records;
      expect(records, hasLength(3));
      for (var i = 0; i < 3; i++) {
        final observed = env.httpClient.requests[i];
        expect(observed.method, 'POST');
        expect(observed.path, '/inference');
        expect(observed.hasStreamingBody, isFalse);
        expect(observed.bodyBytesLength, observed.contentLength);
        final record = records[i];
        expect(record.declaredContentLength, observed.contentLength);
        expect(record.receivedBytes, record.declaredContentLength);
        expect(record.transferEncoding, isNull);
        expect(record.multipartOk, isTrue, reason: '$name: chunk $i multipart');
        expect(record.fields['response_format'], 'json');
        expect(record.fields['timestamps'], '1');
        final header = buildWav16kHeader(expectedLengths[i]);
        expect(record.wavHeaderBytes, header);
        expect(record.wavDataLength, expectedLengths[i]);
        expect(record.pcmBytes, expectedLengths[i]);
        expect(record.pcmMatchesPattern, isTrue);
        expect(
          record.wavDigest,
          _expectedWavDigest(period, offsets[i], expectedLengths[i], header),
          reason: '$name: chunk $i WAV differs from buildWav16k bytes',
        );
        final syncChunk = buildWav16k(
          _patternBytes(expectedLengths[i], period),
        );
        expect(
          _bytesEqual(record.wavHeaderBytes!, syncChunk.sublist(0, 44)),
          isTrue,
          reason: '$name: chunk $i header differs from buildWav16k',
        );
      }

      expect(run.segments, hasLength(3));
      final starts = run.segments.map((segment) => segment.startMs).toList();
      final ends = run.segments.map((segment) => segment.endMs).toList();
      expect(starts, <int>[0, 30000, 60000]);
      expect(ends, <int>[1000, 31000, 61000]);
      expect(run.segments[1].startMs, 30000);
      final baselineStarts = <int>[
        for (final offset in offsets) (offset * 1000) ~/ 32000,
      ];
      final baselineEnds = <int>[
        for (final start in baselineStarts) start + 1000,
      ];
      final offsetsEqualBaseline =
          _intListEquals(starts, baselineStarts) &&
          _intListEquals(ends, baselineEnds);

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));
      final chunkerSeam = await _measureFixedChunkerSeam(
        path: path,
        chunkBytes: chunkBytes,
        expectedPcmBytes: expectedPcm,
        period: period,
      );
      expect(chunkerSeam.chunkLengths, expectedLengths);
      expect(chunkerSeam.peakSegmentBytes, chunkBytes);
      expect(chunkerSeam.completedBytes, expectedPcm);

      _printMetrics(
        name: name,
        minutes: '1.08',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: chunkerSeam.peakSegmentBytes,
        segmentCapBytes: chunkBytes,
        cancelLatencyMs: 'n/a',
        requests: records.length,
        bodyBytes: records.fold<int>(0, (sum, r) => sum + r.receivedBytes),
        offsetsEqualBaseline: '$offsetsEqualBaseline',
        bytesEqualSyncBuild: 'true',
      );
    },
  );

  test(
    'openai-6s-chunks-30m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () => _runOpenAiCase(chunkSeconds: 6),
  );

  test(
    'openai-60s-chunks-30m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () => _runOpenAiCase(chunkSeconds: 60),
  );

  test(
    'iat-5m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      const minutes = 5;
      const seconds = minutes * 60;
      const expectedPcm = seconds * 32000;
      const name = 'iat-5m-16k';
      final period = _syntheticPeriod(16000);
      final scratch = await _tempScratch('anker_metrics_iat_');
      final path = await _writeSyntheticWav(
        scratch,
        5401,
        seconds: seconds,
        sampleRate: 16000,
      );
      final ws = await _startIatServer();
      addTearDown(ws.close);
      final env = await _bootCloud(
        profile: AsrProfile(
          id: 'p_metrics_iat',
          label: 'IAT metrics',
          provider: AsrProviderIds.xfyunIat,
          baseUrl: '${ws.wsBase}/v2/iat',
          timeoutMs: 20000,
          secretRef: 'memory:p_metrics_iat',
        ),
        secret: const AsrSecretBundle(
          appId: 'app-metrics',
          apiKey: 'key-metrics',
          apiSecret: 'secret-metrics',
        ),
      );
      addTearDown(env.dispose);

      final run = await _runBounded(service: env.service, path: path);
      expect(run.error, isNull, reason: '$name: run failed: ${run.error}');
      expect(run.notices, isEmpty);
      expect(run.segments, isEmpty);
      _expectProgress(run.progress, reason: name);
      expect(run.text, 'seg[0]seg[1]seg[2]seg[3]seg[4]seg[5]');
      expect(env.httpClient.requests, isEmpty, reason: 'IAT is WebSocket only');

      final connections = ws.connections;
      expect(connections, hasLength(6), reason: '300 s -> 5 x 55 s + 25 s');
      final frameCounts = <int>[];
      var totalFrames = 0;
      var totalAudio = 0;
      var totalNonZero = 0;
      var allAligned = true;
      var digest = _fnvOffset;
      for (final connection in connections) {
        expect(connection.uri.path, '/v2/iat');
        expect(connection.uri.queryParameters['authorization'], isNotNull);
        final session = _summarizeIatSession(connection, seed: digest);
        digest = session.digest;
        frameCounts.add(session.audioFrames);
        totalFrames += session.audioFrames;
        totalAudio += session.audioBytes;
        totalNonZero += session.nonZeroBytes;
        if (!session.aligned) allAligned = false;
      }
      expect(
        frameCounts,
        <int>[1375, 1375, 1375, 1375, 1375, 625],
        reason: '55 s segments carry 1375 frames, the 25 s tail 625',
      );
      expect(totalFrames, 7500);
      expect(allAligned, isTrue);
      expect(totalAudio, expectedPcm);
      expect(totalNonZero, greaterThan(0));
      final expectedDigest = _periodDigest(period, 0, expectedPcm);
      expect(digest, expectedDigest);

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));
      final segmenterSeam = await _measureSegmenterSeam(
        path: path,
        maxSeconds: 55,
        lookbackSeconds: 3,
        frameBytes: 1280,
        expectedPcmBytes: expectedPcm,
        expectedLengths: <int>[
          1760000,
          1760000,
          1760000,
          1760000,
          1760000,
          800000,
        ],
        period: period,
      );
      expect(segmenterSeam.peakSegmentBytes, 1760000);
      expect(segmenterSeam.peakSegmentBytes, lessThanOrEqualTo(1760000));

      _printMetrics(
        name: name,
        minutes: '$minutes',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: segmenterSeam.peakSegmentBytes,
        segmentCapBytes: 55 * 32000,
        cancelLatencyMs: 'n/a',
        requests: connections.length,
        bodyBytes: totalAudio,
        offsetsEqualBaseline: 'n/a',
        bytesEqualSyncBuild: '${digest == expectedDigest}',
      );
    },
  );

  test(
    'doubao-11m-16k',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      const minutes = 11;
      const seconds = minutes * 60;
      const expectedPcm = seconds * 32000;
      const name = 'doubao-11m-16k';
      final period = _syntheticPeriod(16000);
      final scratch = await _tempScratch('anker_metrics_doubao_');
      final path = await _writeSyntheticWav(
        scratch,
        5601,
        seconds: seconds,
        sampleRate: 16000,
      );
      final ws = await _startDoubaoServer();
      addTearDown(ws.close);
      final env = await _bootCloud(
        profile: AsrProfile(
          id: 'p_metrics_doubao',
          label: 'Doubao metrics',
          provider: AsrProviderIds.doubaoStream,
          baseUrl: ws.wsBase,
          timeoutMs: 20000,
          options: const <String, Object?>{
            'resourceId': 'volc.seedasr.sauc.duration',
            'authMode': 'appKey',
          },
          secretRef: 'memory:p_metrics_doubao',
        ),
        secret: const AsrSecretBundle(
          appId: 'app-metrics',
          accessToken: 'token-metrics',
        ),
      );
      addTearDown(env.dispose);

      final run = await _runBounded(service: env.service, path: path);
      expect(run.error, isNull, reason: '$name: run failed: ${run.error}');
      expect(run.notices, isEmpty);
      expect(run.segments, isEmpty);
      _expectProgress(run.progress, reason: name);
      expect(run.text, 'seg[0]seg[1]');
      expect(env.httpClient.requests, isEmpty, reason: 'Doubao is WebSocket only');

      final connections = ws.connections;
      expect(connections, hasLength(2), reason: '660 s -> 600 s + 60 s');
      final frameCounts = <int>[];
      var totalAudio = 0;
      var digest = _fnvOffset;
      for (final connection in connections) {
        final summary = _summarizeDoubaoSession(connection, seed: digest);
        digest = summary.digest;
        frameCounts.add(summary.audioFrames);
        totalAudio += summary.audioBytes;
        expect(summary.unalignedFrames, 0, reason: '6400 B fast-push frames');
        expect(summary.lastFrames, 1);
        expect(summary.lastAudioBytes, 0);
      }
      expect(
        frameCounts,
        <int>[3000, 300],
        reason: '600 s segment carries 3000 frames, the 60 s tail 300',
      );
      expect(totalAudio, expectedPcm);
      final expectedDigest = _periodDigest(period, 0, expectedPcm);
      expect(digest, expectedDigest);

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));
      final segmenterSeam = await _measureSegmenterSeam(
        path: path,
        maxSeconds: 600,
        lookbackSeconds: 5,
        frameBytes: 1280,
        expectedPcmBytes: expectedPcm,
        expectedLengths: <int>[19200000, 1920000],
        period: period,
      );
      expect(segmenterSeam.peakSegmentBytes, 19200000);
      expect(segmenterSeam.peakSegmentBytes, lessThanOrEqualTo(19200000));

      _printMetrics(
        name: name,
        minutes: '$minutes',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: segmenterSeam.peakSegmentBytes,
        segmentCapBytes: 600 * 32000,
        cancelLatencyMs: 'n/a',
        requests: connections.length,
        bodyBytes: totalAudio,
        offsetsEqualBaseline: 'n/a',
        bytesEqualSyncBuild: '${digest == expectedDigest}',
      );
    },
  );

  test(
    'lfasr-60s-16k',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      const minutes = 1;
      const seconds = 60;
      const expectedPcm = seconds * 32000;
      const expectedWavLength = 44 + expectedPcm;
      const name = 'lfasr-60s-16k';
      final period = _syntheticPeriod(16000);
      final scratch = await _tempScratch('anker_metrics_lfasr_');
      final path = await _writeSyntheticWav(
        scratch,
        5501,
        seconds: seconds,
        sampleRate: 16000,
      );
      final server = await _MetricsHttpServer.start(
        captureRawBody: true,
        jsonFor: (index, record) {
          if (record.path == '/v2/api/upload') {
            return <String, Object?>{
              'code': '000000',
              'data': 'order-metrics',
            };
          }
          if (record.path == '/v2/api/getResult') {
            return <String, Object?>{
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
                              <String, Object?>{'w': 'lfasr-metrics'},
                            ],
                          },
                        ],
                      },
                    ],
                  },
                },
              },
            };
          }
          return <String, Object?>{'code': '500', 'desc': 'unexpected path'};
        },
      );
      addTearDown(server.close);
      final env = await _bootCloud(
        profile: AsrProfile(
          id: 'p_metrics_lfasr',
          label: 'LFASR metrics',
          provider: AsrProviderIds.xfyunLfasr,
          baseUrl: server.baseUrl,
          timeoutMs: 10000,
          chunkSeconds: 6,
          options: <String, Object?>{
            'fileMode': 'auto',
            'iatBaseUrl': '${server.baseUrl}/v2/iat',
          },
          secretRef: 'memory:p_metrics_lfasr',
        ),
        secret: const AsrSecretBundle(
          appId: 'app-metrics',
          apiKey: 'key-metrics',
          apiSecret: 'secret-metrics',
        ),
      );
      addTearDown(env.dispose);

      final run = await _runBounded(service: env.service, path: path);
      expect(run.error, isNull, reason: '$name: run failed: ${run.error}');
      expect(run.notices, isEmpty);
      expect(run.segments, isEmpty);
      _expectProgress(run.progress, reason: name);
      expect(run.text, 'lfasr-metrics');

      expect(env.httpClient.requests, hasLength(2));
      final uploadObserved = env.httpClient.requests[0];
      expect(uploadObserved.method, 'POST');
      expect(uploadObserved.path, '/v2/api/upload');
      expect(
        uploadObserved.hasStreamingBody,
        isTrue,
        reason: '$name: upload must stream',
      );
      expect(uploadObserved.bodyBytesLength, 0);
      expect(uploadObserved.contentLength, expectedWavLength);
      expect(uploadObserved.streamingBodyContentLength, expectedWavLength);
      final resultObserved = env.httpClient.requests[1];
      expect(resultObserved.method, 'POST');
      expect(resultObserved.path, '/v2/api/getResult');
      expect(resultObserved.hasStreamingBody, isFalse);
      expect(resultObserved.contentLength, 0);

      expect(server.records, hasLength(2));
      final upload = server.records[0];
      expect(upload.path, '/v2/api/upload');
      expect(upload.mimeType, 'application/octet-stream');
      expect(upload.transferEncoding, isNull);
      expect(upload.declaredContentLength, expectedWavLength);
      expect(upload.receivedBytes, upload.declaredContentLength);
      expect(upload.queryParameters['fileSize'], '$expectedWavLength');
      expect(upload.queryParameters['duration'], '60000');
      expect(upload.queryParameters['audioMode'], 'fileStream');
      expect(upload.queryParameters['fileName'], 'audio.wav');
      expect(upload.queryParameters['appId'], 'app-metrics');
      expect(upload.queryParameters['signa'], isNotEmpty);
      expect(upload.rawBody, isNotNull);
      final expectedUpload = buildWav16k(_patternBytes(expectedPcm, period));
      expect(
        _bytesEqual(upload.rawBody!, expectedUpload),
        isTrue,
        reason: '$name: streamed upload equals buildWav16k bytes',
      );
      expect(
        upload.rawDigest,
        _foldHash(_fnvOffset, expectedUpload),
        reason: '$name: streamed upload digest',
      );
      final result = server.records[1];
      expect(result.path, '/v2/api/getResult');
      expect(result.queryParameters['orderId'], 'order-metrics');
      expect(result.queryParameters['appId'], 'app-metrics');
      expect(result.receivedBytes, 0);
      expect(result.declaredContentLength, 0);

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));

      _printMetrics(
        name: name,
        minutes: '$minutes',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: 0,
        segmentCapBytes: 0,
        cancelLatencyMs: 'n/a',
        requests: server.records.length,
        bodyBytes: upload.receivedBytes + result.receivedBytes,
        offsetsEqualBaseline: 'n/a',
        bytesEqualSyncBuild: 'true',
      );
    },
  );

  test(
    'local-engine-streaming-30m-16k-cancel',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      const minutes = 30;
      const seconds = minutes * 60;
      const expectedPcm = seconds * 32000;
      const name = 'local-engine-streaming-30m-16k-cancel';
      final scratch = await _tempScratch('anker_metrics_cancel_');
      final path = await _writeSyntheticWav(
        scratch,
        5701,
        seconds: seconds,
        sampleRate: 16000,
      );
      final trigger = Completer<void>();
      final release = Completer<void>();
      var paused = false;
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final server = await _MetricsHttpServer.start(
        jsonFor: (index, record) => <String, Object?>{'text': 'late'},
        onRequestChunk: (record) async {
          if (!paused && record.receivedBytes >= 4 * 1024 * 1024) {
            paused = true;
            if (!trigger.isCompleted) trigger.complete();
            await release.future;
          }
        },
      );
      addTearDown(server.close);
      final env = await _bootLocalEngine(enginePort: server.port, chunkSeconds: 30);
      addTearDown(env.dispose);

      var cancelRequested = false;
      final runFuture = _runBounded(
        service: env.service,
        path: path,
        isCancelled: () => cancelRequested,
      );
      await trigger.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail('$name: stream never reached the pause threshold'),
      );
      cancelRequested = true;
      final cancelWatch = Stopwatch()..start();
      final run = await runFuture.timeout(const Duration(seconds: 15));
      cancelWatch.stop();
      if (!release.isCompleted) release.complete();

      expect(
        run.error,
        isA<LocalTranscriptionCancelled>(),
        reason: '$name: cancel must map to cancelled, got ${run.error}',
      );
      expect(run.text, isEmpty);
      expect(run.progress.contains(1.0), isFalse);
      final cancelLatencyMs =
          (cancelWatch.elapsedMicroseconds / 1000).toStringAsFixed(1);

      expect(env.httpClient.requests, hasLength(1));
      final observed = env.httpClient.requests.single;
      expect(observed.path, '/inference');
      expect(observed.hasStreamingBody, isTrue);
      expect(server.records, hasLength(1));
      final record = server.records.single;
      expect(record.declaredContentLength, observed.contentLength);
      expect(record.declaredContentLength, greaterThan(expectedPcm));
      expect(record.receivedBytes, greaterThanOrEqualTo(4 * 1024 * 1024));
      expect(
        record.receivedBytes,
        lessThan(record.declaredContentLength),
        reason: '$name: cancel must stop the stream before the end',
      );

      final sourceSeam = await _measureSourceSeam(
        path: path,
        expectedPcmBytes: expectedPcm,
        sampleRate: 16000,
      );
      expect(sourceSeam.peakSourceChunkBytes, lessThanOrEqualTo(_maxStreamChunkBytes));

      _printMetrics(
        name: name,
        minutes: '$minutes',
        run: run,
        peakChunkBytes: sourceSeam.peakSourceChunkBytes,
        peakSegmentBytes: 0,
        segmentCapBytes: 0,
        cancelLatencyMs: cancelLatencyMs,
        requests: server.records.length,
        bodyBytes: record.receivedBytes,
        offsetsEqualBaseline: 'n/a',
        bytesEqualSyncBuild: 'n/a',
      );
    },
  );
}
