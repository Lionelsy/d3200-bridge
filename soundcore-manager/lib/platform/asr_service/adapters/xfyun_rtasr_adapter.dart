import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'cloud_adapter_support.dart';
import 'xfyun_errors.dart';
import 'xfyun_signing.dart';

export 'xfyun_signing.dart' show xfyunRtasrSigna, xfyunMd5Hex;

/// iFlytek real-time voice transcription (RTASR) WebSocket adapter.
///
/// Wire contract: raw 16 kHz PCM16 binary frames, `{"end": true}` on close,
/// and JSON text responses whose `data` field is itself a JSON string carrying
/// `cn.st.rt[].ws[].cw[].w`. `type=0` marks a final segment and `type=1` an
/// intermediate result. The session stays open for long takes; final output is
/// emitted on close rather than reconnecting per sentence.
class AsrXfyunRtasrAdapter implements AsrProviderAdapter {
  const AsrXfyunRtasrAdapter({this.now});

  static const String defaultBaseUrl = 'wss://rtasr.xfyun.cn';
  static const String defaultPath = '/v1/ws';

  final DateTime Function()? now;

  @override
  String get id => AsrProviderIds.xfyunRtasr;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: false,
    supportsStream: true,
    hasHealthProbe: false,
    fileViaStream: false,
  );

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'default': AsrSecretMode(
        required: <String>{AsrSecretFields.appId, AsrSecretFields.apiKey},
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

  Uri buildSignedUri(AsrProfile profile, AsrSecretBundle secret) {
    final timestamp = (now ?? DateTime.now)().millisecondsSinceEpoch ~/ 1000;
    final signa = xfyunRtasrSigna(
      appId: secret.appId,
      apiKey: secret.apiKey,
      timestampSeconds: timestamp,
    );
    final uri = resolveCloudWsEndpoint(
      profile,
      defaultBaseUrl: defaultBaseUrl,
      defaultPath: defaultPath,
      query: <String, String>{
        'appid': secret.appId,
        'ts': '$timestamp',
        'signa': signa,
      },
    );
    if (uri == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    return uri;
  }

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) {
    if (secret.appId.trim().isEmpty || secret.apiKey.trim().isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    return _XfyunRtasrSession(
      uri: buildSignedUri(profile, secret),
      timeout: Duration(milliseconds: profile.timeoutMs.clamp(1000, 120000)),
      out: out,
    );
  }
}

class _XfyunRtasrSession implements AsrCancellableStreamSession {
  _XfyunRtasrSession({
    required this.uri,
    required this.timeout,
    required this.out,
  }) {
    _connectFuture = _connect();
  }

  // Bound audio buffered before the handshake completes (30 s @ 16 kHz PCM16).
  static const int _maxPendingAudioBytes = 16000 * 2 * 30;

  final Uri uri;
  final Duration timeout;
  final AsrStreamOutput out;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final Completer<void> _done = Completer<void>();
  late final Future<void> _connectFuture;
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Future<void>? _closeFuture;

  bool _closing = false;
  bool _closed = false;
  bool _failed = false;
  bool _finalEmitted = false;
  bool _readyEmitted = false;
  bool _endSent = false;
  final CloudPcmQueue _pendingAudio = CloudPcmQueue(
    maxBytes: _maxPendingAudioBytes,
  );
  String _committed = '';
  String _partial = '';

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        timeout: timeout,
        redactQuery: true,
      );
      if (_closed) {
        await connection.close();
        return;
      }
      _connection = connection;
      _subscription = connection.messages.listen(
        _onMessage,
        onError: (Object error) {
          if (_failed || _closed) return;
          _fail(
            const AsrProviderError(
              kind: AsrProviderErrorKind.network,
              userMessageKey: AsrErrorKeys.network,
              retryable: true,
            ),
          );
        },
        onDone: () {
          if (_closed || _failed) return;
          if (!_closing) {
            // A server-side close mid-take must surface as a retryable error
            // so the take layer reconnects instead of silently dropping audio.
            _fail(
              const AsrProviderError(
                kind: AsrProviderErrorKind.network,
                userMessageKey: AsrErrorKeys.network,
                retryable: true,
              ),
            );
            return;
          }
          _completeDone();
        },
      );
      final pending = _pendingAudio.takeRemaining();
      if (pending.isNotEmpty) connection.sendBytes(pending);
      _emitReady();
    } on AsrTransportException catch (error) {
      if (error.statusCode != null) {
        _fail(
          mapXfyunHandshakeStatus(
            error.statusCode!,
            providerCode: error.statusCode.toString(),
          ),
        );
      } else {
        _fail(mapCloudWsTransportError(error));
      }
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

  void _emitReady() {
    if (_readyEmitted || _closed || _failed) return;
    _readyEmitted = true;
    out.onReady?.call();
    if (!_events.isClosed) _events.add(const AsrStreamEvent.ready());
  }

  void _emitPartial(String text) {
    if (_closed || _failed) return;
    out.onPartial?.call(text);
    if (!_events.isClosed) _events.add(AsrStreamEvent.partial(text));
  }

  void _emitFinal(String text) {
    if (_finalEmitted) return;
    _finalEmitted = true;
    out.onFinal?.call(text);
    if (!_events.isClosed) _events.add(AsrStreamEvent.finalText(text));
  }

  void _fail(AsrProviderError error) {
    if (_failed || _closed) return;
    _failed = true;
    out.onError?.call(error);
    if (!_events.isClosed) _events.add(AsrStreamEvent.error(error));
    _completeDone();
    unawaited(_dispose(sendEnd: false).then((_) async {
      if (!_events.isClosed) await _events.close();
    }));
  }

  void _completeDone() {
    if (!_done.isCompleted) _done.complete();
  }

  void _onMessage(Object? raw) {
    if (_closed) return;
    if (raw is! String) return;
    Map<String, dynamic>? map;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) map = decoded;
    } catch (_) {
      return;
    }
    if (map == null) return;
    final action = map['action'];
    final code = map['code'];
    if (action == 'error') {
      _fail(mapXfyunErrorCode(code));
      return;
    }
    final parsedCode = _parseCode(code);
    if (parsedCode != null && parsedCode != 0) {
      _fail(mapXfyunErrorCode(parsedCode));
      return;
    }
    if (action != 'result') return;
    final data = map['data'];
    Map<String, dynamic>? payload;
    if (data is String) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map<String, dynamic>) payload = decoded;
      } catch (_) {}
    } else if (data is Map<String, dynamic>) {
      payload = data;
    }
    if (payload == null) return;
    final result = _parseResult(payload);
    if (result.text.isEmpty) return;
    if (result.isFinal) {
      _committed = _join(_committed, result.text);
      _partial = '';
      _emitPartial(_committed);
      if (_closing && !_done.isCompleted) _completeDone();
    } else {
      _partial = result.text;
      _emitPartial(_join(_committed, _partial));
    }
  }

  ({String text, bool isFinal}) _parseResult(Map<String, dynamic> data) {
    Map<String, dynamic>? st;
    final cn = data['cn'];
    if (cn is Map) {
      final maybe = cn['st'];
      if (maybe is Map<String, dynamic>) st = maybe;
      if (maybe is Map) st = Map<String, dynamic>.from(maybe);
    }
    if (st == null) {
      final direct = data['st'];
      if (direct is Map) st = Map<String, dynamic>.from(direct);
    }
    final rtRaw =
        st?['rt'] ?? data['rt'] ?? (cn is Map ? cn['rt'] : null);
    var isFinal = false;
    final buffer = StringBuffer();
    if (rtRaw is List) {
      for (final item in rtRaw) {
        if (item is! Map) continue;
        final type = _parseCode(item['type']);
        if (type == 0) isFinal = true;
        final wsList = item['ws'];
        if (wsList is List) {
          for (final ws in wsList) {
            if (ws is! Map) continue;
            final cwList = ws['cw'];
            if (cwList is List) {
              for (final cw in cwList) {
                if (cw is! Map) continue;
                final word = cw['w'];
                if (word is String) buffer.write(word);
              }
            }
          }
        }
      }
    }
    final ls = st?['ls'];
    if (ls == true) isFinal = true;
    return (text: buffer.toString().trim(), isFinal: isFinal);
  }

  String _join(String prefix, String suffix) {
    if (prefix.isEmpty) return suffix;
    if (suffix.isEmpty) return prefix;
    return '$prefix$suffix';
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || _failed || chunk.isEmpty) return;
    final connection = _connection;
    if (connection == null || _closing) {
      _pendingAudio.add(chunk);
      return;
    }
    connection.sendBytes(chunk);
  }

  @override
  Future<void> close() {
    _closeFuture ??= _closeInternal();
    return _closeFuture!;
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _failed = true;
    _closed = true;
    _pendingAudio.clear();
    _completeDone();
    await _dispose(sendEnd: false);
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _closeInternal() async {
    if (_closed) return;
    _closing = true;
    try {
      await _connectFuture.timeout(timeout);
    } catch (_) {}
    if (!_failed && _connection != null) {
      final pending = _pendingAudio.takeRemaining();
      if (pending.isNotEmpty) _connection!.sendBytes(pending);
    }
    if (!_failed && !_endSent && _connection != null) {
      _endSent = true;
      _connection!.sendText(const <String, Object?>{'end': true});
    }
    if (!_failed && !_done.isCompleted) {
      try {
        await _done.future.timeout(timeout);
      } on TimeoutException {
        // Use the accumulated text as the bounded fallback.
      }
    }
    if (!_failed) {
      final text = _committed.isNotEmpty
          ? _committed
          : _partial;
      _emitFinal(text);
    }
    await _dispose(sendEnd: false);
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _dispose({required bool sendEnd}) async {
    if (sendEnd && !_endSent) {
      _endSent = true;
      _connection?.sendText(const <String, Object?>{'end': true});
    }
    try {
      await _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    final connection = _connection;
    _connection = null;
    if (connection != null) {
      try {
        await connection.close();
      } catch (_) {}
    }
    _completeDone();
  }
}

int? _parseCode(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}
