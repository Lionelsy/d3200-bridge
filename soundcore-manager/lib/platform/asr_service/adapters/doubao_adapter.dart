import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'doubao_protocol.dart';

/// Volcengine Doubao BigModel binary streaming adapter (SAUC WebSocket).
///
/// Input chunks are 16 kHz mono PCM16; the adapter buffers them into 200 ms
/// (6400-byte) frames, gzip-compresses each frame and terminates the stream
/// with a negative-sequence last frame.
class AsrDoubaoAdapter implements AsrProviderAdapter {
  const AsrDoubaoAdapter({this.now});

  static const String defaultEndpoint =
      'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async';
  static const String defaultResourceId = 'volc.seedasr.sauc.duration';
  static const String authModeAppKey = 'appKey';
  static const String authModeSingle = 'apiKey';
  static const int frameBytes = 6400;
  static const int frameMilliseconds = 200;
  static const int maxFastPushSeconds = 600;

  final DateTime Function()? now;

  @override
  String get id => AsrProviderIds.doubaoStream;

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
      authModeAppKey: AsrSecretMode(
        required: <String>{AsrSecretFields.appId, AsrSecretFields.accessToken},
      ),
      authModeSingle: AsrSecretMode(
        required: <String>{AsrSecretFields.apiKey},
      ),
    },
    defaultMode: authModeAppKey,
    optionFields: <String, List<String>>{
      'resourceId': <String>[],
    },
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.none;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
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
  ) {
    final uri = _endpointUri(profile.baseUrl);
    if (uri == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    final headers = buildHeaders(profile, secret, requestId: _uuidV4());
    return _DoubaoStreamSession(
      uri: uri,
      headers: headers,
      payload: _initialPayload(profile),
      timeout: Duration(milliseconds: profile.timeoutMs),
      out: out,
      compress: _boolOption(profile, 'compress', true),
    );
  }

  /// Builds the per-connection auth/resource headers.
  Map<String, String> buildHeaders(
    AsrProfile profile,
    AsrSecretBundle secret, {
    String? requestId,
  }) {
    final mode = secretSchema.resolveModeName(profile);
    final headers = <String, String>{
      'X-Api-Resource-Id':
          profile.optionString('resourceId') ?? defaultResourceId,
      'X-Api-Request-Id': requestId ?? _uuidV4(),
    };
    if (mode == authModeSingle) {
      if (secret.apiKey.isNotEmpty) headers['X-Api-Key'] = secret.apiKey;
    } else {
      if (secret.appId.isNotEmpty) headers['X-Api-App-Key'] = secret.appId;
      if (secret.accessToken.isNotEmpty) {
        headers['X-Api-Access-Key'] = secret.accessToken;
      }
    }
    return headers;
  }

  /// Splits a 16 kHz PCM16 recording into ≤10 minute segments, preferring a
  /// silence boundary near each limit so fast-push file transcription does not
  /// cut in the middle of speech when avoidable.
  static List<Uint8List> splitFastPushPcm16k(
    Uint8List pcm16k, {
    int maxSeconds = maxFastPushSeconds,
    int frameMilliseconds = 40,
    int silenceThresholdRms = 350,
  }) {
    final safeMaxSeconds = maxSeconds < 1 ? 1 : maxSeconds;
    final frameBytes = (16000 * 2 * frameMilliseconds) ~/ 1000;
    final maxBytes = 16000 * 2 * safeMaxSeconds;
    if (pcm16k.length <= maxBytes) {
      return <Uint8List>[Uint8List.fromList(pcm16k)];
    }
    final segments = <Uint8List>[];
    var start = 0;
    while (start < pcm16k.length) {
      final remaining = pcm16k.length - start;
      if (remaining <= maxBytes) {
        segments.add(Uint8List.sublistView(pcm16k, start));
        break;
      }
      final limit = start + maxBytes;
      var cut = limit;
      // Look back at most 5 seconds for a 40 ms silent frame boundary.
      var foundSilenceEnd = -1;
      final lookback = min(start + 5 * 16000 * 2, limit - frameBytes);
      var pos = start;
      while (pos + frameBytes <= limit) {
        if (pos >= lookback && _isSilentFrame(pcm16k, pos, frameBytes, silenceThresholdRms)) {
          foundSilenceEnd = pos + frameBytes;
        }
        pos += frameBytes;
      }
      if (foundSilenceEnd > start) cut = foundSilenceEnd;
      if (cut <= start) cut = limit;
      if (cut > pcm16k.length) cut = pcm16k.length;
      segments.add(Uint8List.sublistView(pcm16k, start, cut));
      start = cut;
    }
    return segments;
  }

  /// Fast-push transcription helper: splits long audio at ≤10 min segments and
  /// pushes each segment through the streaming protocol, concatenating finals.
  Future<String> transcribePcm16k(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List pcm16k, {
    Duration? timeout,
  }) async {
    final segments = splitFastPushPcm16k(pcm16k);
    final buffer = StringBuffer();
    for (final segment in segments) {
      final result = await _transcribeSegment(
        profile,
        secret,
        segment,
        timeout: timeout,
      );
      buffer.write(result);
    }
    return buffer.toString();
  }

  Future<String> _transcribeSegment(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List pcm, {
    Duration? timeout,
  }) async {
    final completer = Completer<String>();
    final session = openStream(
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
    );
    session.events.listen((event) {
      if (event.type == AsrStreamEventType.finalText &&
          !completer.isCompleted) {
        completer.complete(event.text ?? '');
      } else if (event.type == AsrStreamEventType.error &&
          !completer.isCompleted) {
        completer.completeError(
          AsrProviderException(event.error ?? const AsrProviderError(
            kind: AsrProviderErrorKind.unknown,
            userMessageKey: AsrErrorKeys.unknown,
          )),
        );
      }
    });
    session.sendPcm16(pcm);
    unawaited(session.close());
    final limit = timeout ?? Duration(milliseconds: profile.timeoutMs);
    return completer.future.timeout(
      limit,
      onTimeout: () => throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.timeout,
          userMessageKey: AsrErrorKeys.timeout,
          retryable: true,
        ),
      ),
    );
  }

  Map<String, Object?> _initialPayload(AsrProfile profile) {
    final options = profile.options;
    final request = <String, Object?>{
      if (profile.model.trim().isNotEmpty)
        'model_name': profile.model.trim(),
      'enable_itn': _boolOption(profile, 'enableItn', true),
      'enable_punc': _boolOption(profile, 'enablePunc', true),
      'enable_ddc': _boolOption(profile, 'enableDdc', true),
      'show_utterances': _boolOption(profile, 'showUtterances', true),
      if (profile.language.trim().isNotEmpty)
        'language': profile.language.trim(),
    };
    for (final key in const <String>[
      'enable_nonstream',
      'result_type',
      'end_window_size',
      'vad_segment',
    ]) {
      if (options.containsKey(key)) request[key] = options[key];
    }
    return <String, Object?>{
      'user': <String, Object?>{
        'uid': profile.optionString('uid') ?? 'd3200-bridge',
      },
      'audio': <String, Object?>{
        'format': 'pcm',
        'codec': 'raw',
        'rate': 16000,
        'bits': 16,
        'channel': 1,
      },
      'request': request,
    };
  }
}

bool _boolOption(AsrProfile profile, String key, bool fallback) {
  final value = profile.options[key];
  if (value is bool) return value;
  if (value is String) {
    final lower = value.trim().toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0') return false;
  }
  return fallback;
}

bool _isSilentFrame(
  Uint8List pcm,
  int offset,
  int length,
  int thresholdRms,
) {
  if (offset + length > pcm.length || length < 2) return true;
  final view = ByteData.sublistView(pcm);
  var sumSquares = 0.0;
  var count = 0;
  for (var pos = offset; pos + 1 < offset + length; pos += 2) {
    final sample = view.getInt16(pos, Endian.little);
    sumSquares += sample * sample;
    count++;
  }
  if (count == 0) return true;
  final rms = sqrt(sumSquares / count);
  return rms < thresholdRms;
}

Uri? _endpointUri(String rawBaseUrl) {
  final trimmed = rawBaseUrl.trim();
  if (trimmed.isEmpty) return Uri.parse(AsrDoubaoAdapter.defaultEndpoint);
  final endpoint = AsrEndpoint.tryParse(trimmed);
  if (endpoint == null) return null;
  final uri = Uri.parse(endpoint.wsBase);
  if (uri.host.isEmpty) return null;
  return uri;
}

String _uuidV4() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

class _DoubaoStreamSession implements AsrStreamSession {
  _DoubaoStreamSession({
    required this.uri,
    required this.headers,
    required this.payload,
    required this.timeout,
    required this.out,
    this.compress = true,
  }) {
    unawaited(_connect());
  }

  final Uri uri;
  final Map<String, String> headers;
  final Map<String, Object?> payload;
  final Duration timeout;
  final AsrStreamOutput out;
  final bool compress;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final BytesBuilder _pendingAudio = BytesBuilder(copy: false);
  final Completer<void> _done = Completer<void>();
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Timer? _closeTimer;
  bool _closed = false;
  bool _connected = false;
  bool _closing = false;
  bool _lastFrameSent = false;
  int _sequence = 1;
  String _latestText = '';
  bool _finalEmitted = false;

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        headers: headers,
        timeout: timeout,
        redactQuery: true,
      );
      if (_closed) {
        await connection.close();
        return;
      }
      _connection = connection;
      _connected = true;
      _subscription = connection.messages.listen(
        _onData,
        onError: (_) => _fail(
          const AsrProviderError(
            kind: AsrProviderErrorKind.network,
            userMessageKey: AsrErrorKeys.network,
            retryable: true,
          ),
        ),
        onDone: () {
          if (!_closed && !_finalEmitted) {
            _fail(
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
      final initial = encodeDoubaoFullClientRequest(
        sequence: _sequence++,
        payload: payload,
        compress: compress,
      );
      connection.sendBytes(initial);
      out.onReady?.call();
      _events.add(const AsrStreamEvent.ready());
      _flushAudio();
      if (_closing) _sendLastFrame();
    } on AsrTransportException catch (error) {
      _fail(_mapTransportError(error));
    } catch (_) {
      _fail(
        const AsrProviderError(
          kind: AsrProviderErrorKind.network,
          userMessageKey: AsrErrorKeys.network,
          retryable: true,
        ),
      );
    }
  }

  void _flushAudio() {
    final connection = _connection;
    if (connection == null || !connection.isOpen) return;
    while (!_lastFrameSent && _pendingAudio.length >= AsrDoubaoAdapter.frameBytes) {
      final bytes = _pendingAudio.takeBytes();
      final frame = bytes.sublist(0, AsrDoubaoAdapter.frameBytes);
      final rest = bytes.sublist(AsrDoubaoAdapter.frameBytes);
      if (rest.isNotEmpty) _pendingAudio.add(rest);
      connection.sendBytes(
        encodeDoubaoAudioRequest(
          sequence: _sequence++,
          audio: frame,
          isLast: false,
          compress: compress,
        ),
      );
    }
  }

  void _sendLastFrame() {
    final connection = _connection;
    if (connection == null || !connection.isOpen || _lastFrameSent) return;
    _lastFrameSent = true;
    final remaining = _pendingAudio.takeBytes();
    connection.sendBytes(
      encodeDoubaoAudioRequest(
        sequence: _sequence++,
        audio: remaining,
        isLast: true,
        compress: compress,
      ),
    );
    _startCloseTimer();
  }

  void _startCloseTimer() {
    _closeTimer?.cancel();
    _closeTimer = Timer(timeout, () {
      if (_closed) return;
      _fail(
        const AsrProviderError(
          kind: AsrProviderErrorKind.timeout,
          userMessageKey: AsrErrorKeys.timeout,
          retryable: true,
        ),
      );
    });
  }

  void _onData(Object? data) {
    if (_closed) return;
    if (data is Uint8List) {
      _handleBinary(data);
    } else if (data is List<int>) {
      _handleBinary(Uint8List.fromList(data));
    } else if (data is String) {
      _handleText(data);
    }
  }

  void _handleText(String text) {
    String? code;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        code = decoded['code']?.toString();
        if (code == null && decoded['error'] is Map) {
          code = (decoded['error'] as Map)['code']?.toString();
        }
      }
    } catch (_) {
      // Text frames are unusual for SAUC; parse them below as JSON errors only.
    }
    if (code != null && code != '0') {
      _fail(mapDoubaoErrorCode(code));
      return;
    }
    // Plain text frames may carry JSON error objects without a numeric code.
    if (text.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map && decoded.containsKey('error')) {
          _fail(
            const AsrProviderError(
              kind: AsrProviderErrorKind.server,
              userMessageKey: AsrErrorKeys.server,
              retryable: true,
            ),
          );
        }
      } catch (_) {}
    }
  }

  void _handleBinary(Uint8List bytes) {
    DoubaoResponse response;
    try {
      response = parseDoubaoResponse(bytes);
    } catch (_) {
      _fail(
        const AsrProviderError(
          kind: AsrProviderErrorKind.unknown,
          userMessageKey: AsrErrorKeys.unknown,
        ),
      );
      return;
    }
    if (response.isServerError) {
      _fail(mapDoubaoErrorCode(response.errorCode ?? _errorCodeFromPayload(response)));
      return;
    }
    if (response.isServerAck) return;
    if (!response.isServerFullResponse) return;
    final payload = response.payloadMsg;
    if (payload is Map) {
      final nestedError = payload['error'];
      final code = nestedError is Map
          ? nestedError['code']
          : (payload['code'] != null && payload['code'] != 0
                ? payload['code']
                : null);
      if (code != null && payload['result'] == null) {
        _fail(mapDoubaoErrorCode(code));
        return;
      }
    }
    final text = _extractText(payload);
    final isLast =
        response.isLastPackage ||
        response.flags & DoubaoFlags.negSequence != 0 ||
        (response.sequence != null && response.sequence! < 0);
    if (text.isNotEmpty) _latestText = text;
    if (isLast) {
      final finalText = text.isEmpty ? _latestText : text;
      if (!_finalEmitted) {
        _finalEmitted = true;
        out.onFinal?.call(finalText);
        _emit(AsrStreamEvent.finalText(finalText));
      }
      unawaited(_finish());
    } else if (text.isNotEmpty) {
      out.onPartial?.call(text);
      _emit(AsrStreamEvent.partial(text));
    }
  }

  Object? _errorCodeFromPayload(DoubaoResponse response) {
    final payload = response.payloadMsg;
    if (payload is Map) {
      if (payload['code'] != null) return payload['code'];
      final error = payload['error'];
      if (error is Map && error['code'] != null) return error['code'];
    }
    return response.errorCode;
  }

  String _extractText(Object? payload) {
    if (payload is! Map) return '';
    final result = payload['result'];
    if (result is Map) {
      final text = result['text'];
      if (text is String && text.trim().isNotEmpty) return text.trim();
      final utterances = result['utterances'];
      if (utterances is List) {
        final buffer = StringBuffer();
        for (final item in utterances) {
          if (item is Map && item['text'] is String) {
            buffer.write(item['text'] as String);
          }
        }
        final joined = buffer.toString().trim();
        if (joined.isNotEmpty) return joined;
      }
    }
    final text = payload['text'];
    if (text is String) return text.trim();
    final utterances = payload['utterances'];
    if (utterances is List) {
      final buffer = StringBuffer();
      for (final item in utterances) {
        if (item is Map && item['text'] is String) {
          buffer.write(item['text'] as String);
        }
      }
      return buffer.toString().trim();
    }
    return '';
  }

  void _emit(AsrStreamEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _fail(AsrProviderError error) {
    if (_closed) return;
    out.onError?.call(error);
    _emit(AsrStreamEvent.error(error));
    unawaited(_finish());
  }

  Future<void> _finish() async {
    if (_closed) return;
    _closed = true;
    _closeTimer?.cancel();
    await _subscription?.cancel();
    await _connection?.close();
    if (!_done.isCompleted) _done.complete();
    await _events.close();
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || chunk.isEmpty) return;
    _pendingAudio.add(chunk);
    if (_connected) _flushAudio();
  }

  @override
  Future<void> close() async {
    if (_closed) {
      if (!_done.isCompleted) await _done.future;
      return;
    }
    _closing = true;
    if (_connected) {
      _flushAudio();
      _sendLastFrame();
    } else {
      // Connection may still be in progress; _connect sends the last frame
      // after the initial request. Bound the wait allowed for handshake/final.
      _startCloseTimer();
    }
    await Future.any<void>(<Future<void>>[_done.future, _timeoutFuture()]);
    await _finish();
  }

  Future<void> _timeoutFuture() => Future<void>.delayed(
    timeout + const Duration(seconds: 1),
  );
}

/// Maps Doubao server error codes per the SAUC protocol.
AsrProviderError mapDoubaoErrorCode(
  Object? rawCode, {
  int? httpStatus,
}) {
  final code = _asInt(rawCode);
  final providerCode = code?.toString() ?? rawCode?.toString();
  if (code == 45000001) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.invalidRequest,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.invalidRequest,
    );
  }
  if (code == 45000002) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.emptyAudio,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.emptyAudio,
    );
  }
  if (code == 45000081) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.keepAudioContinuous,
      retryable: true,
    );
  }
  if (code == 45000151) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.invalidRequest,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.invalidAudioFormat,
    );
  }
  if (code == 55000000 || code == 55000001 || code == 55001010) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.server,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.server,
      retryable: true,
    );
  }
  if (httpStatus != null) {
    return mapDoubaoHttpError(httpStatus, providerCode: providerCode);
  }
  return AsrProviderError(
    kind: AsrProviderErrorKind.unknown,
    httpStatus: httpStatus,
    providerCode: providerCode,
    userMessageKey: AsrErrorKeys.unknown,
  );
}

AsrProviderError mapDoubaoHttpError(int status, {String? providerCode}) {
  if (status == 401 || status == 403) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (status == 429) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.quota,
      retryable: true,
    );
  }
  if (status >= 500) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.server,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.server,
      retryable: true,
    );
  }
  return AsrProviderError(
    kind: AsrProviderErrorKind.invalidRequest,
    httpStatus: status,
    providerCode: providerCode,
    userMessageKey: AsrErrorKeys.invalidRequest,
  );
}

AsrProviderError _mapTransportError(AsrTransportException error) {
  if (error.isAuth || error.statusCode == 401 || error.statusCode == 403) {
    return mapDoubaoHttpError(
      error.statusCode ?? 401,
      providerCode: error.statusCode?.toString(),
    );
  }
  if (error.kind == AsrTransportFailure.timeout) {
    return const AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      userMessageKey: AsrErrorKeys.timeout,
      retryable: true,
    );
  }
  if (error.statusCode != null) {
    return mapDoubaoHttpError(error.statusCode!);
  }
  return const AsrProviderError(
    kind: AsrProviderErrorKind.network,
    userMessageKey: AsrErrorKeys.network,
    retryable: true,
  );
}

int? _asInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}
