import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'xfyun_errors.dart';
import 'xfyun_signing.dart';

export 'xfyun_errors.dart'
    show
        mapXfyunErrorCode,
        mapXfyunHandshakeStatus,
        mapXfyunIatCode,
        mapXfyunLfasrCode;
export 'xfyun_signing.dart'
    show
        xfyunIatAuthorization,
        xfyunIatSignature,
        xfyunIatSignedUri,
        xfyunLfasrSigna,
        xfyunMd5Hex,
        xfyunRfc1123Date;

/// iFlytek voice dictation (IAT) WebSocket adapter.
///
/// Sends 16 kHz PCM16 as base64 JSON frames of 1280 bytes (40 ms). The
/// single-session limit is handled by [XfyunIatRotationTracker]: pre-open the
/// next session after T+45 s, switch at the first ≥300 ms silence after T+50 s,
/// and hard-cut at T+58 s. Each segment receives its own freshly signed URL.
class AsrXfyunIatAdapter implements AsrProviderAdapter {
  const AsrXfyunIatAdapter({
    this.now,
    this.rotationPolicy = const XfyunIatRotationPolicy(),
  });

  static const String defaultHost = 'iat-api.xfyun.cn';
  static const String defaultPath = '/v2/iat';
  static const String defaultEndpoint = 'wss://$defaultHost$defaultPath';
  static const int frameBytes = 1280;
  static const int frameMilliseconds = 40;

  final DateTime Function()? now;
  final XfyunIatRotationPolicy rotationPolicy;

  @override
  String get id => AsrProviderIds.xfyunIat;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: false,
    supportsStream: true,
    hasHealthProbe: false,
    fileViaStream: true,
  );

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'default': AsrSecretMode(
        required: <String>{
          AsrSecretFields.appId,
          AsrSecretFields.apiKey,
          AsrSecretFields.apiSecret,
        },
      ),
    },
    defaultMode: 'default',
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.none;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    throw const AsrProviderException(
      AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        userMessageKey: AsrErrorKeys.invalidRequest,
      ),
    );
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    throw const AsrProviderException(
      AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        userMessageKey: AsrErrorKeys.invalidRequest,
      ),
    );
  }

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) => _openStreamWithPolicy(profile, secret, out, rotationPolicy);

  AsrStreamSession _openStreamWithPolicy(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
    XfyunIatRotationPolicy policy,
  ) {
    final baseUri = _xfyunEndpointUri(
      profile.baseUrl,
      defaultUri: defaultEndpoint,
    );
    if (baseUri == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    return _XfyunIatSession(
      baseUri: baseUri,
      path: baseUri.path.isEmpty ? defaultPath : baseUri.path,
      profile: profile,
      secret: secret,
      out: out,
      now: now ?? DateTime.now,
      rotationPolicy: policy,
    );
  }

  /// Helper for batch-style callers (detail-page file upload): pushes the
  /// whole 16 kHz PCM buffer through one streaming session and returns the
  /// final transcript. Fast-pushing happens in wall-clock milliseconds, so a
  /// ≤55 s file finishes before the rotation timer fires.
  Future<String> transcribePcm16k(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List pcm16k, {
    Duration? timeout,
    AsrRequestAbort? abort,
  }) async {
    if (pcm16k.isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.emptyAudio,
          userMessageKey: AsrErrorKeys.emptyAudio,
        ),
      );
    }
    if (abort?.isAborted ?? false) {
      throw const AsrRequestCancelledException();
    }
    final completer = Completer<String>();
    final session = _openStreamWithPolicy(
      profile,
      secret,
      AsrStreamOutput(
        onFinal: (text) {
          if (!completer.isCompleted) completer.complete(text);
        },
        onError: (error) {
          if (!completer.isCompleted) {
            completer.completeError(AsrProviderException(error));
          }
        },
      ),
      XfyunIatRotationPolicy.fileTranscription,
    );
    final sub = session.events.listen((event) {
      if (event.type == AsrStreamEventType.finalText &&
          !completer.isCompleted) {
        completer.complete(event.text ?? '');
      } else if (event.type == AsrStreamEventType.error &&
          !completer.isCompleted) {
        completer.completeError(
          AsrProviderException(
            event.error ??
                const AsrProviderError(
                  kind: AsrProviderErrorKind.unknown,
                  userMessageKey: AsrErrorKeys.unknown,
                ),
          ),
        );
      }
    });
    unawaited(completer.future.then((_) {}, onError: (_) {}));
    abort?.whenAborted.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(const AsrRequestCancelledException());
      }
    });
    try {
      // Feed in <=1 s slices and yield between them so the event loop (and the
      // cancellation timer) stays responsive while a long segment streams.
      const sliceBytes = 32000;
      for (var offset = 0; offset < pcm16k.length; offset += sliceBytes) {
        if (abort?.isAborted ?? false) {
          throw const AsrRequestCancelledException();
        }
        final end = offset + sliceBytes < pcm16k.length
            ? offset + sliceBytes
            : pcm16k.length;
        session.sendPcm16(Uint8List.sublistView(pcm16k, offset, end));
        await Future<void>.delayed(Duration.zero);
      }
      // A cancel may have landed in the yield after the last slice. Completing
      // the stream would send its completion frame, so check once more: the
      // finally block below then cancels the session without final frames.
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
      unawaited(session.close());
      final limit = timeout ?? Duration(milliseconds: profile.timeoutMs);
      return await completer.future.timeout(
        limit,
        onTimeout: () => throw const AsrProviderException(
          AsrProviderError(
            kind: AsrProviderErrorKind.timeout,
            userMessageKey: AsrErrorKeys.timeout,
            retryable: true,
          ),
        ),
      );
    } finally {
      await sub.cancel();
      try {
        if (abort?.isAborted ?? false) {
          if (session is _XfyunIatSession) {
            await session.cancel();
          } else {
            unawaited(session.close().catchError((Object _) {}));
          }
        } else {
          await session.close();
        }
      } catch (_) {}
    }
  }
}

Uri? _xfyunEndpointUri(String rawBaseUrl, {required String defaultUri}) {
  final trimmed = rawBaseUrl.trim();
  if (trimmed.isEmpty) return Uri.parse(defaultUri);
  final endpoint = AsrEndpoint.tryParse(trimmed);
  if (endpoint == null) return null;
  final uri = Uri.parse(endpoint.wsBase);
  if (uri.host.isEmpty) return null;
  return uri;
}

/// Rotation timing constants for a single IAT session.
class XfyunIatRotationPolicy {
  const XfyunIatRotationPolicy({
    this.preOpenAfter = const Duration(seconds: 45),
    this.switchMinElapsed = const Duration(seconds: 50),
    this.silenceSwitch = const Duration(milliseconds: 300),
    this.hardCut = const Duration(seconds: 58),
    this.frameMilliseconds = 40,
    this.silenceRmsThreshold = 350,
  });

  final Duration preOpenAfter;
  final Duration switchMinElapsed;
  final Duration silenceSwitch;
  final Duration hardCut;
  final int frameMilliseconds;
  final int silenceRmsThreshold;

  /// Offline whole-file segments are pre-split to ≤55 s and must not create
  /// unused pre-opened WebSocket sessions while fast-pushing audio.
  static const XfyunIatRotationPolicy fileTranscription =
      XfyunIatRotationPolicy(
        preOpenAfter: Duration(days: 3650),
        switchMinElapsed: Duration(days: 3650),
        hardCut: Duration(days: 3650),
      );
}

enum XfyunIatRotationAction { none, preOpen, switchSegment, hardCut }

/// Pure state machine deciding when to pre-open, switch or hard-cut an IAT
/// session.
///
/// Rotation is driven by the number of PCM samples actually sent when the
/// caller supplies [sampleCount] (the authoritative audio clock), falling back
/// to the caller-provided timestamp for existing callers/tests. Silence is
/// accumulated per processed frame.
class XfyunIatRotationTracker {
  XfyunIatRotationTracker({
    required this.policy,
    required DateTime startedAt,
  }) {
    _startedAt = startedAt;
  }

  final XfyunIatRotationPolicy policy;
  late DateTime _startedAt;
  bool preOpenRequested = false;
  int consecutiveSilenceMs = 0;
  int _samplesProcessed = 0;

  DateTime get startedAt => _startedAt;

  void reset(DateTime startedAt) {
    _startedAt = startedAt;
    preOpenRequested = false;
    consecutiveSilenceMs = 0;
    _samplesProcessed = 0;
  }

  XfyunIatRotationAction step({
    required DateTime now,
    required bool isSilentFrame,
    int sampleCount = 0,
  }) {
    if (isSilentFrame) {
      consecutiveSilenceMs += policy.frameMilliseconds;
    } else {
      consecutiveSilenceMs = 0;
    }
    if (sampleCount > 0) _samplesProcessed += sampleCount;
    final wallElapsed = now.difference(_startedAt);
    final sampleElapsed = Duration(
      microseconds: _samplesProcessed > 0
          ? (_samplesProcessed * 1000000) ~/ 16000
          : 0,
    );
    final elapsed = _samplesProcessed > 0 &&
            sampleElapsed > Duration.zero &&
            wallElapsed < sampleElapsed
        ? sampleElapsed
        : wallElapsed;
    if (elapsed >= policy.hardCut) return XfyunIatRotationAction.hardCut;
    if (elapsed >= policy.switchMinElapsed &&
        consecutiveSilenceMs >= policy.silenceSwitch.inMilliseconds) {
      return XfyunIatRotationAction.switchSegment;
    }
    if (!preOpenRequested && elapsed >= policy.preOpenAfter) {
      preOpenRequested = true;
      return XfyunIatRotationAction.preOpen;
    }
    return XfyunIatRotationAction.none;
  }
}

/// Merges iFlytek `wpgs` dynamic-correction results (`apd` / `rpl` / `rg`).
///
/// Official semantics (讯飞开放平台「语音听写（流式版）WebAPI」动态修正
/// `dwa=wpgs` 文档): each result carries `sn`; when `pgs=="rpl"`, old slices
/// whose `sn` is in the closed interval `rg=[start, end]` are removed before
/// the current `sn` result is written. `ls`/`seg_id` mark a sentence or
/// session boundary: slices before the boundary are committed and never
/// deleted by a later segment's `rg`/`sn` reuse.
class XfyunIatResultMerger {
  final Map<int, String> _segments = <int, String>{};
  final StringBuffer _committed = StringBuffer();
  int _lastSn = 0;
  String? _segmentKey;

  String get text {
    final keys = _segments.keys.toList()..sort();
    final active = keys.map((key) => _segments[key] ?? '').join();
    return '${_committed.toString()}$active';
  }

  bool get isEmpty => _committed.isEmpty && _segments.isEmpty;

  String apply(Object? result) {
    if (result is! Map) return text;
    final rawSn = result['sn'];
    final int sn;
    if (rawSn == null) {
      sn = _lastSn + 1;
    } else {
      final parsed = _tryParseInt(rawSn);
      if (parsed == null || parsed <= 0) return text;
      sn = parsed;
    }
    final pgs = result['pgs']?.toString();
    int? rangeLower;
    int? rangeUpper;
    if (pgs == 'rpl') {
      final rg = result['rg'];
      if (rg is! List || rg.length < 2) return text;
      final start = _tryParseInt(rg[0]);
      final end = _tryParseInt(rg[1]);
      if (start == null || end == null || start <= 0 || end <= 0) {
        return text;
      }
      rangeLower = min(start, end);
      rangeUpper = max(start, end);
    }
    final segId = result['seg_id'] ?? result['segId'];
    final segKey = segId?.toString();
    if (segKey != null && segKey.isNotEmpty) {
      if (_segmentKey != null && _segmentKey != segKey) {
        _commitActiveSegment();
      }
      _segmentKey = segKey;
    }
    if (sn > _lastSn) _lastSn = sn;
    final incoming = _extractText(result);
    if (rangeLower != null && rangeUpper != null) {
      // Closed interval by official `rg=[start, end]` semantics: every old
      // sn in the range is removed before writing the current sn.
      _segments.removeWhere(
        (key, _) => key >= rangeLower! && key <= rangeUpper!,
      );
    }
    _segments[sn] = incoming;
    final ls = result['ls'];
    final isLast =
        ls == true ||
        ls == 1 ||
        (ls is String && ls.toLowerCase() == 'true');
    if (isLast) _commitActiveSegment();
    return text;
  }

  void _commitActiveSegment() {
    if (_segments.isEmpty) return;
    final keys = _segments.keys.toList()..sort();
    for (final key in keys) {
      _committed.write(_segments[key] ?? '');
    }
    _segments.clear();
    _lastSn = 0;
  }

  void clear() {
    _segments.clear();
    _committed.clear();
    _lastSn = 0;
    _segmentKey = null;
  }

  static String _extractText(Map<Object?, Object?> result) {
    final ws = result['ws'];
    if (ws is List) {
      final buffer = StringBuffer();
      for (final item in ws) {
        if (item is! Map) continue;
        final cw = item['cw'];
        if (cw is List) {
          Map? best;
          num bestScore = double.negativeInfinity;
          Map? first;
          for (final word in cw) {
            if (word is! Map) continue;
            final text = word['w'];
            if (text is! String) continue;
            first ??= word;
            final score = word['sc'];
            final numeric = score is num
                ? score
                : (score is String ? num.tryParse(score.trim()) : null);
            if (best == null ||
                (numeric != null &&
                    (numeric > bestScore ||
                        (numeric == bestScore &&
                            best['w'] == null)))) {
              best = word;
              bestScore = numeric ?? double.negativeInfinity;
            }
          }
          final chosen = best ?? first;
          if (chosen != null && chosen['w'] is String) {
            buffer.write(chosen['w'] as String);
          }
        } else if (item['w'] is String) {
          buffer.write(item['w'] as String);
        }
      }
      if (buffer.isNotEmpty) return buffer.toString();
    }
    final direct = result['text'];
    if (direct is String) return direct;
    return '';
  }
}

Map<String, Object?> xfyunIatFirstFrame({
  required String appId,
  required Uint8List audio,
  String language = 'zh_cn',
  String accent = 'mandarin',
  String? dwa,
  int eos = 2000,
  Map<String, Object?> extraBusiness = const <String, Object?>{},
}) {
  final business = <String, Object?>{
    'language': language,
    'domain': 'iat',
    'accent': accent,
    if (dwa != null && dwa.isNotEmpty) 'dwa': dwa,
    'eos': eos,
    'vad_eos': eos,
    ...extraBusiness,
  };
  return <String, Object?>{
    'common': <String, Object?>{'app_id': appId},
    'business': business,
    'data': <String, Object?>{
      'status': 0,
      'format': 'audio/L16;rate=16000',
      'encoding': 'raw',
      'audio': base64Encode(audio),
    },
  };
}

Map<String, Object?> xfyunIatAudioFrame(Uint8List audio) =>
    <String, Object?>{
      'data': <String, Object?>{
        'status': 1,
        'format': 'audio/L16;rate=16000',
        'encoding': 'raw',
        'audio': base64Encode(audio),
      },
    };

Map<String, Object?> xfyunIatLastFrame() => <String, Object?>{
  'data': <String, Object?>{'status': 2},
};

/// Splits PCM16 into 1280-byte (40 ms) frames; the last frame may be shorter.
List<Uint8List> splitXfyunIatFrames(Uint8List pcm16k) {
  final frames = <Uint8List>[];
  var offset = 0;
  while (offset < pcm16k.length) {
    final end = min(offset + AsrXfyunIatAdapter.frameBytes, pcm16k.length);
    frames.add(Uint8List.fromList(pcm16k.sublist(offset, end)));
    offset = end;
  }
  return frames;
}

bool isSilentPcm16Frame(
  Uint8List frame, {
  int thresholdRms = 350,
}) {
  if (frame.length < 2) return true;
  final view = ByteData.sublistView(frame);
  var sumSquares = 0.0;
  var count = 0;
  for (var pos = 0; pos + 1 < frame.length; pos += 2) {
    final sample = view.getInt16(pos, Endian.little);
    sumSquares += sample * sample;
    count++;
  }
  if (count == 0) return true;
  return sqrt(sumSquares / count) < thresholdRms;
}

String _normalizeIatLanguage(String raw) {
  final lower = raw.trim().toLowerCase();
  if (lower.isEmpty) return 'zh_cn';
  if (lower == 'zh' || lower == 'zh-cn' || lower == 'zh_cn') return 'zh_cn';
  if (lower == 'en' || lower == 'en-us' || lower == 'en_us') return 'en_us';
  return lower;
}

int _parseInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim()) ?? 0;
  return 0;
}

int? _tryParseInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.isFinite ? raw.toInt() : null;
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

class _IatSegment {
  _IatSegment({
    required this.session,
    required this.index,
    required this.startedAt,
  }) : merger = XfyunIatResultMerger();

  final _XfyunIatSession session;
  final int index;
  final DateTime startedAt;
  final XfyunIatResultMerger merger;
  final List<Uint8List> _pendingFrames = <Uint8List>[];
  final Completer<void> finished = Completer<void>();

  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Timer? _finishTimer;
  bool _connecting = false;
  bool _finishRequested = false;
  bool _firstFrameSent = false;
  bool _finalSent = false;
  bool _failed = false;
  bool _disposed = false;
  String currentText = '';
  String? finalText;
  bool get isFinal => finalText != null;
  String get displayText => finalText ?? currentText;
  bool get didSendAnyFrame => _firstFrameSent;

  Uri _signedUri() {
    return xfyunIatSignedUri(
      baseUri: session.baseUri,
      apiKey: session.secret.apiKey,
      apiSecret: session.secret.apiSecret,
      now: session.now(),
      path: session.path,
    );
  }

  Future<void> connect() async {
    if (_connecting || _disposed || _connection != null) return;
    _connecting = true;
    try {
      final connection = await AsrWebSocketConnection.connect(
        _signedUri(),
        timeout: session.timeout,
        redactQuery: true,
      );
      if (_disposed) {
        await connection.close();
        return;
      }
      _connection = connection;
      _subscription = connection.messages.listen(
        _onData,
        onError: (_) => session._failSegment(
          this,
          const AsrProviderError(
            kind: AsrProviderErrorKind.network,
            userMessageKey: AsrErrorKeys.network,
            retryable: true,
          ),
        ),
        onDone: () {
          if (!_disposed && !isFinal && !_failed) {
            session._failSegment(
              this,
              const AsrProviderError(
                kind: AsrProviderErrorKind.network,
                userMessageKey: AsrErrorKeys.network,
                retryable: true,
              ),
            );
          }
        },
        cancelOnError: false,
      );
      session._onSegmentConnected(this);
      final queued = List<Uint8List>.from(_pendingFrames);
      _pendingFrames.clear();
      for (final frame in queued) {
        _sendAudioNow(frame);
      }
      if (_finishRequested && !_finalSent) _sendLastNow();
    } on AsrTransportException catch (error) {
      session._failSegment(this, _mapIatTransportError(error));
    } catch (_) {
      session._failSegment(
        this,
        const AsrProviderError(
          kind: AsrProviderErrorKind.network,
          userMessageKey: AsrErrorKeys.network,
          retryable: true,
        ),
      );
    } finally {
      _connecting = false;
    }
  }

  void sendAudioFrame(Uint8List frame) {
    if (_disposed || isFinal || _failed) return;
    if (_connection == null) {
      _pendingFrames.add(Uint8List.fromList(frame));
      return;
    }
    _sendAudioNow(frame);
  }

  void _sendAudioNow(Uint8List frame) {
    final connection = _connection;
    if (connection == null || !connection.isOpen || _finalSent) return;
    final Map<String, Object?> message;
    if (!_firstFrameSent) {
      final language = _normalizeIatLanguage(session.profile.language);
      final dwaOption = session.profile.optionString('dwa');
      final dwa = dwaOption ??
          (language.startsWith('zh') ? 'wpgs' : null);
      final eos = _intOption(
        session.profile,
        'eos',
        _intOption(session.profile, 'vad_eos', 2000),
      );
      message = xfyunIatFirstFrame(
        appId: session.secret.appId,
        audio: frame,
        language: language,
        accent: session.profile.optionString('accent') ?? 'mandarin',
        dwa: dwa,
        eos: eos,
      );
      _firstFrameSent = true;
    } else {
      message = xfyunIatAudioFrame(frame);
    }
    connection.sendText(message);
  }

  void finish() {
    if (_disposed || _failed) return;
    _finishRequested = true;
    if (_connection == null) {
      // connection still opening; connect() sends the final frame after flush
      if (!_connecting) unawaited(connect());
      return;
    }
    _sendLastNow();
  }

  void _sendLastNow() {
    if (_finalSent || _disposed) return;
    final connection = _connection;
    if (connection == null || !connection.isOpen) return;
    _finalSent = true;
    connection.sendText(xfyunIatLastFrame());
    _finishTimer?.cancel();
    _finishTimer = Timer(session.timeout, () {
      if (isFinal || _disposed) return;
      _completeFinal(currentText);
    });
  }

  void _onData(Object? data) {
    if (_disposed || _failed) return;
    if (data is! String) return;
    Object? decoded;
    try {
      decoded = jsonDecode(data);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final code = decoded['code'];
    if (code != null && _parseInt(code) != 0) {
      session._failSegment(this, mapXfyunIatCode(code));
      return;
    }
    final dataMap = decoded['data'];
    if (dataMap is! Map) return;
    final result = dataMap['result'];
    if (result is Map) {
      currentText = merger.apply(result);
    }
    final status = dataMap['status'];
    final statusCode = status == null ? null : _parseInt(status);
    if (statusCode == 2) {
      final finalValue = currentText.isEmpty ? merger.text : currentText;
      currentText = finalValue;
      session._onSegmentUpdate(this);
      _completeFinal(finalValue);
    } else {
      session._onSegmentUpdate(this);
    }
  }

  void _completeFinal(String value) {
    if (isFinal || _disposed) return;
    finalText = value;
    currentText = value;
    _finishTimer?.cancel();
    if (!finished.isCompleted) finished.complete();
    unawaited(_closeConnection());
    session._onSegmentFinalized(this);
  }

  Future<void> _closeConnection() async {
    _finishTimer?.cancel();
    _finishTimer = null;
    if (_disposed) return;
    _disposed = true;
    final subscription = _subscription;
    _subscription = null;
    try {
      await subscription?.cancel();
    } catch (_) {}
    try {
      await _connection?.close();
    } catch (_) {}
    _connection = null;
  }

  void disposeUnused() {
    if (_disposed) return;
    _disposed = true;
    _finishTimer?.cancel();
    if (!finished.isCompleted) finished.complete();
    final subscription = _subscription;
    final connection = _connection;
    _subscription = null;
    _connection = null;
    unawaited(subscription?.cancel() ?? Future<void>.value());
    unawaited(connection?.close() ?? Future<void>.value());
  }

  void abandonWithError() {
    _failed = true;
    _disposed = true;
    _finishTimer?.cancel();
    _finishTimer = null;
    if (!finished.isCompleted) finished.complete();
    final subscription = _subscription;
    final connection = _connection;
    _subscription = null;
    _connection = null;
    unawaited(subscription?.cancel() ?? Future<void>.value());
    unawaited(connection?.close() ?? Future<void>.value());
  }
}

class _XfyunIatSession implements AsrCancellableStreamSession {
  _XfyunIatSession({
    required this.baseUri,
    required this.path,
    required this.profile,
    required this.secret,
    required this.out,
    required this.now,
    required this.rotationPolicy,
  }) : timeout = Duration(milliseconds: profile.timeoutMs) {
    _tracker = XfyunIatRotationTracker(
      policy: rotationPolicy,
      startedAt: now(),
    );
    final segment = _createSegment();
    _active = segment;
    unawaited(segment.connect());
  }

  final Uri baseUri;
  final String path;
  final AsrProfile profile;
  final AsrSecretBundle secret;
  final AsrStreamOutput out;
  final DateTime Function() now;
  final XfyunIatRotationPolicy rotationPolicy;
  final Duration timeout;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final BytesBuilder _frameBuffer = BytesBuilder(copy: false);
  final List<_IatSegment> _segments = <_IatSegment>[];
  final Completer<void> _shutdown = Completer<void>();

  late final XfyunIatRotationTracker _tracker;
  late _IatSegment _active;
  bool _closed = false;
  bool _closing = false;
  bool _failed = false;
  bool _receivedAudio = false;
  bool _readyEmitted = false;
  bool _finalEmitted = false;
  String _lastPartial = '';
  Future<void>? _closeFuture;

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  _IatSegment _createSegment() {
    final segment = _IatSegment(
      session: this,
      index: _segments.length,
      startedAt: now(),
    );
    _segments.add(segment);
    return segment;
  }

  void _onSegmentConnected(_IatSegment segment) {
    if (_closed && !_closing) return;
    if (!_readyEmitted) {
      _readyEmitted = true;
      out.onReady?.call();
      _emit(const AsrStreamEvent.ready());
    }
  }

  void _onSegmentUpdate(_IatSegment segment) {
    if (_closed && !_closing) return;
    final combined = _combinedText();
    if (combined.isEmpty || combined == _lastPartial) return;
    _lastPartial = combined;
    out.onPartial?.call(combined);
    _emit(AsrStreamEvent.partial(combined));
  }

  void _onSegmentFinalized(_IatSegment segment) {
    if (segment.index == _active.index && _closing) {
      _maybeEmitFinal();
      return;
    }
    if (segment.index == _active.index &&
        !_closing &&
        !_failed &&
        !_closed) {
      // The provider finalized the active segment before the App asked to
      // stop (for example an early status=2); emit it so the take layer can
      // rotate to a fresh session instead of silently dropping later audio.
      _emitFinal(_finalCombinedText());
    }
  }

  String _combinedText() {
    final buffer = StringBuffer();
    for (final segment in _segments) {
      buffer.write(segment.displayText);
    }
    return buffer.toString();
  }

  String _finalCombinedText() {
    final buffer = StringBuffer();
    for (final segment in _segments) {
      buffer.write(segment.finalText ?? segment.currentText);
    }
    return buffer.toString();
  }

  void _ensureNextSegment() {
    if (_segments.isEmpty || identical(_segments.last, _active)) {
      final next = _createSegment();
      unawaited(next.connect());
    }
  }

  void _processFrame(Uint8List frame) {
    final nowValue = now();
    final silent = isSilentPcm16Frame(
      frame,
      thresholdRms: rotationPolicy.silenceRmsThreshold,
    );
    final action = _tracker.step(
      now: nowValue,
      isSilentFrame: silent,
      sampleCount: frame.length ~/ 2,
    );
    switch (action) {
      case XfyunIatRotationAction.none:
        break;
      case XfyunIatRotationAction.preOpen:
        _ensureNextSegment();
      case XfyunIatRotationAction.switchSegment:
      case XfyunIatRotationAction.hardCut:
        _ensureNextSegment();
        final currentIndex = _segments.indexOf(_active);
        final next = currentIndex + 1 < _segments.length
            ? _segments[currentIndex + 1]
            : null;
        if (next != null) {
          final previous = _active;
          previous.finish();
          _active = next;
          _tracker.reset(nowValue);
          unawaited(next.connect());
        }
    }
    _active.sendAudioFrame(frame);
  }

  void _drainFrames() {
    const frameBytes = AsrXfyunIatAdapter.frameBytes;
    if (_frameBuffer.length < frameBytes) return;
    final bytes = _frameBuffer.takeBytes();
    final completeLength = bytes.length - (bytes.length % frameBytes);
    var offset = 0;
    while (offset < completeLength) {
      final frame = Uint8List.sublistView(bytes, offset, offset + frameBytes);
      offset += frameBytes;
      _processFrame(frame);
    }
    if (offset < bytes.length) {
      _frameBuffer.add(
        Uint8List.fromList(Uint8List.sublistView(bytes, offset)),
      );
    }
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || _closing || _failed || chunk.isEmpty) return;
    _receivedAudio = true;
    _frameBuffer.add(chunk);
    _drainFrames();
  }

  void _onFrameBufferResidual(Uint8List residual) {
    if (residual.isEmpty) return;
    _active.sendAudioFrame(residual);
  }

  void _emit(AsrStreamEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _emitFinal(String text) {
    if (_finalEmitted) return;
    _finalEmitted = true;
    out.onFinal?.call(text);
    _emit(AsrStreamEvent.finalText(text));
  }

  void _maybeEmitFinal() {
    if (_finalEmitted || !_closing) return;
    if (_active.isFinal) _emitFinal(_finalCombinedText());
  }

  void _failSegment(_IatSegment segment, AsrProviderError error) {
    if (_failed || _closed) return;
    if (segment.isFinal) return;
    if (!identical(segment, _active) &&
        !segment.didSendAnyFrame &&
        _segments.contains(segment)) {
      // Only a pre-opened segment that never sent audio may be dropped without
      // failing the session (for example a server idle-close before it becomes
      // active). An earlier active segment still awaiting its final keeps its
      // failure visible so no transcript is lost silently.
      _segments.remove(segment);
      segment.abandonWithError();
      return;
    }
    _failed = true;
    out.onError?.call(error);
    _emit(AsrStreamEvent.error(error));
    _shutdownAfterFailure();
  }

  void _shutdownAfterFailure() {
    _closed = true;
    for (final segment in _segments) {
      segment.abandonWithError();
    }
    if (!_shutdown.isCompleted) _shutdown.complete();
    unawaited(_events.close());
  }

  /// Cancels the session immediately without sending final frames or waiting
  /// for server finals. Used by caller cancellation (`AsrRequestAbort`).
  @override
  Future<void> cancel() async {
    _failed = true;
    _closed = true;
    _closing = false;
    for (final segment in _segments) {
      segment.abandonWithError();
    }
    _segments.clear();
    _frameBuffer.clear();
    if (!_shutdown.isCompleted) _shutdown.complete();
    final pending = _closeFuture;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    } else if (!_events.isClosed) {
      await _events.close();
    }
  }

  @override
  Future<void> close() {
    _closeFuture ??= _closeInternal();
    return _closeFuture!;
  }

  Future<void> _closeInternal() async {
    if (_failed) {
      if (!_shutdown.isCompleted) await _shutdown.future;
      return;
    }
    if (_closed) return;
    _closing = true;
    final hadAudio = _receivedAudio ||
        _segments.any((segment) => segment.didSendAnyFrame) ||
        _frameBuffer.length > 0;
    if (!hadAudio) {
      const error = AsrProviderError(
        kind: AsrProviderErrorKind.emptyAudio,
        userMessageKey: AsrErrorKeys.emptyAudio,
      );
      _failed = true;
      out.onError?.call(error);
      _emit(AsrStreamEvent.error(error));
      _shutdownAfterFailure();
      return;
    }
    final residual = _frameBuffer.takeBytes();
    _frameBuffer.clear();
    _onFrameBufferResidual(residual);
    // Any pre-opened segment that never became active is not part of the
    // transcript; close it without sending a final frame.
    final activeIndex = _segments.indexOf(_active);
    for (var i = activeIndex + 1; i < _segments.length; i++) {
      _segments[i].disposeUnused();
    }
    if (_segments.length - 1 > activeIndex) {
      _segments.removeRange(activeIndex + 1, _segments.length);
    }
    _active.finish();
    final pendingFinals = _segments
        .map((segment) => segment.finished.future)
        .toList(growable: false);
    try {
      await Future.wait(pendingFinals).timeout(
        timeout + const Duration(seconds: 2),
      );
    } on TimeoutException {
      for (final segment in _segments) {
        if (!segment.isFinal) segment._finishTimer?.cancel();
      }
      _emitFinal(_finalCombinedText());
    }
    if (!_failed) {
      _emitFinal(_finalCombinedText());
    }
    _closed = true;
    for (final segment in _segments) {
      await segment._closeConnection();
    }
    if (!_shutdown.isCompleted) _shutdown.complete();
    await _events.close();
  }
}

AsrProviderError _mapIatTransportError(AsrTransportException error) {
  if (error.statusCode != null) {
    return mapXfyunHandshakeStatus(
      error.statusCode!,
      providerCode: error.statusCode.toString(),
    );
  }
  if (error.kind == AsrTransportFailure.timeout) {
    return const AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      userMessageKey: AsrErrorKeys.timeout,
      retryable: true,
    );
  }
  if (error.kind == AsrTransportFailure.auth) {
    return const AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  return const AsrProviderError(
    kind: AsrProviderErrorKind.network,
    userMessageKey: AsrErrorKeys.network,
    retryable: true,
  );
}

int _intOption(AsrProfile profile, String key, int fallback) {
  final value = profile.options[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}
