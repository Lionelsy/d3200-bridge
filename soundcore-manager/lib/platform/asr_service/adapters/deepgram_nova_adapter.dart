import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'cloud_adapter_support.dart';

/// Deepgram Nova streaming adapter.
///
/// Authenticates with `Authorization: Token <key>`, streams raw 16 kHz PCM16
/// frames over `listen`, sends `KeepAlive` text frames while idle, and sends
/// `{"type":"CloseStream"}` on close before emitting the final transcript.
class AsrDeepgramNovaAdapter implements AsrProviderAdapter {
  const AsrDeepgramNovaAdapter({
    this.keepAliveInterval = const Duration(seconds: 5),
    this.closeTailWindow = const Duration(seconds: 2),
  });

  static const String defaultBaseUrl = 'wss://api.deepgram.com';
  static const String defaultPath = '/v1/listen';

  final Duration keepAliveInterval;

  /// After the first final Results frame arrives in response to CloseStream,
  /// keep reading for up to this long (or until the server closes) so trailing
  /// final segments are not truncated at the first `is_final`.
  final Duration closeTailWindow;

  @override
  String get id => AsrProviderIds.deepgramNova;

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
      'default': AsrSecretMode(required: <String>{AsrSecretFields.apiKey}),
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

  Uri buildEndpoint(AsrProfile profile) {
    final model = cloudField(profile.model);
    final language = cloudField(profile.language);
    final uri = resolveCloudWsEndpoint(
      profile,
      defaultBaseUrl: defaultBaseUrl,
      defaultPath: defaultPath,
      query: <String, String>{
        if (model.isNotEmpty) 'model': model,
        if (language.isNotEmpty) 'language': language,
        'encoding': 'linear16',
        'sample_rate': '16000',
        'interim_results': 'true',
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
    if (cloudField(profile.model).isEmpty || secret.apiKey.trim().isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    return _DeepgramNovaSession(
      uri: buildEndpoint(profile),
      apiKey: secret.apiKey,
      timeout: Duration(milliseconds: profile.timeoutMs.clamp(1000, 120000)),
      keepAliveInterval: keepAliveInterval,
      closeTailWindow: closeTailWindow,
      out: out,
    );
  }
}

class _DeepgramNovaSession implements AsrCancellableStreamSession {
  _DeepgramNovaSession({
    required this.uri,
    required this.apiKey,
    required this.timeout,
    required this.keepAliveInterval,
    required this.closeTailWindow,
    required this.out,
  }) {
    _connectFuture = _connect();
  }

  static const int _frameBytes = 3200; // 100 ms @ 16 kHz PCM16 mono.
  // Bound audio buffered before the handshake completes (30 s @ 16 kHz PCM16).
  static const int _maxPendingAudioBytes = 16000 * 2 * 30;

  final Uri uri;
  final String apiKey;
  final Duration timeout;
  final Duration keepAliveInterval;
  final Duration closeTailWindow;
  final AsrStreamOutput out;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final Completer<void> _closedCompleter = Completer<void>();
  final CloudPcmQueue _audio = CloudPcmQueue(maxBytes: _maxPendingAudioBytes);
  late final Future<void> _connectFuture;
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Future<void>? _closeFuture;
  Timer? _keepAliveTimer;
  Timer? _closeTailTimer;

  bool _closing = false;
  bool _closed = false;
  bool _failed = false;
  bool _finalEmitted = false;
  bool _readyEmitted = false;
  bool _closeStreamSent = false;
  String _committed = '';
  String _interim = '';

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        headers: <String, String>{
          'Authorization': 'Token $apiKey',
        },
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
        onError: (_) {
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
          if (!_closedCompleter.isCompleted) _closedCompleter.complete();
        },
      );
      _drainAudio();
      _startKeepAlive();
      _emitReady();
    } on AsrTransportException catch (error) {
      _fail(mapCloudWsTransportError(error));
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

  void _startKeepAlive() {
    _keepAliveTimer?.cancel();
    if (keepAliveInterval <= Duration.zero) return;
    _keepAliveTimer = Timer.periodic(keepAliveInterval, (_) {
      if (_closed || _failed || _closing) return;
      _connection?.sendText(const <String, Object?>{'type': 'KeepAlive'});
    });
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
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _closeTailTimer?.cancel();
    _closeTailTimer = null;
    out.onError?.call(error);
    if (!_events.isClosed) _events.add(AsrStreamEvent.error(error));
    unawaited(_dispose().then((_) async {
      if (!_events.isClosed) await _events.close();
    }));
  }

  void _onMessage(Object? raw) {
    if (_closed || _failed) return;
    if (raw is! String) return;
    Map<String, dynamic>? map;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) map = decoded;
    } catch (_) {
      return;
    }
    if (map == null) return;
    final type = map['type'];
    if (type == 'Error') {
      _fail(
        AsrProviderError(
          kind: AsrProviderErrorKind.server,
          providerCode: sanitizeAsrProviderCode(
            map['code'] ?? map['err_code'],
          ),
          userMessageKey: AsrErrorKeys.server,
          retryable: true,
        ),
      );
      return;
    }
    if (type != 'Results') return;
    final channel = map['channel'];
    if (channel is! Map) return;
    final alternatives = channel['alternatives'];
    if (alternatives is! List || alternatives.isEmpty) return;
    final first = alternatives.first;
    if (first is! Map) return;
    final transcript = first['transcript'];
    if (transcript is! String) return;
    final text = transcript.trim();
    final isFinal = map['is_final'] == true;
    if (isFinal) {
      if (text.isNotEmpty) {
        _committed = _join(_committed, text);
      }
      _interim = '';
      if (_committed.isNotEmpty) _emitPartial(_committed);
      if (_closing && !_closedCompleter.isCompleted) {
        // Wait for the server to close (or a bounded tail window) so trailing
        // final Results frames after CloseStream are still collected.
        _closeTailTimer?.cancel();
        if (closeTailWindow <= Duration.zero) {
          _closedCompleter.complete();
        } else {
          _closeTailTimer = Timer(closeTailWindow, () {
            if (!_closedCompleter.isCompleted) _closedCompleter.complete();
          });
        }
      }
    } else if (text.isNotEmpty) {
      _interim = text;
      _emitPartial(_join(_committed, _interim));
    }
  }

  String _join(String prefix, String suffix) {
    if (prefix.isEmpty) return suffix;
    if (suffix.isEmpty) return prefix;
    return '$prefix $suffix';
  }

  void _sendAudioFrame(Uint8List frame) {
    if (_connection == null || _failed || _closed) return;
    _connection!.sendBytes(frame);
  }

  void _drainAudio() {
    while (_audio.length >= _frameBytes) {
      final frame = _audio.take(_frameBytes);
      _sendAudioFrame(frame);
    }
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || _closing || _failed || chunk.isEmpty) return;
    _audio.add(chunk);
    if (_connection != null) _drainAudio();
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
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _closeTailTimer?.cancel();
    _closeTailTimer = null;
    _audio.clear();
    await _dispose();
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _closeInternal() async {
    if (_closed) return;
    _closing = true;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    try {
      await _connectFuture.timeout(timeout);
    } catch (_) {}
    if (!_failed && _connection != null) {
      _drainAudio();
      final residual = _audio.takeRemaining();
      if (residual.isNotEmpty) _sendAudioFrame(residual);
      if (!_closeStreamSent) {
        _closeStreamSent = true;
        _connection!.sendText(const <String, Object?>{'type': 'CloseStream'});
      }
      if (!_closedCompleter.isCompleted) {
        try {
          await _closedCompleter.future.timeout(timeout);
        } on TimeoutException {
          // Use the accumulated text as the bounded fallback.
        }
      }
    }
    if (!_failed) {
      final text = _committed.isNotEmpty ? _committed : _interim;
      _emitFinal(text);
    }
    await _dispose();
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _dispose() async {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _closeTailTimer?.cancel();
    _closeTailTimer = null;
    _audio.clear();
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
    if (!_closedCompleter.isCompleted) _closedCompleter.complete();
  }
}
