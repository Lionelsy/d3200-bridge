import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'cloud_adapter_support.dart';

AsrProviderError mapTogetherRealtimeError({
  Object? code,
  String? message,
}) {
  final rawCode = code?.toString().trim();
  final lower = '${rawCode ?? ''} ${message ?? ''}'.toLowerCase();
  final providerCode = sanitizeAsrProviderCode(rawCode);
  if (lower.contains('auth') ||
      lower.contains('unauthorized') ||
      lower.contains('forbidden') ||
      lower.contains('api key') ||
      lower.contains('apikey')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (lower.contains('quota') ||
      lower.contains('rate') ||
      lower.contains('limit') ||
      lower.contains('credit')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.quota,
      retryable: true,
    );
  }
  if (lower.contains('timeout')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.timeout,
      retryable: true,
    );
  }
  if (lower.contains('server') || lower.contains('internal')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.server,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.server,
      retryable: true,
    );
  }
  return AsrProviderError(
    kind: AsrProviderErrorKind.invalidRequest,
    providerCode: providerCode,
    userMessageKey: AsrErrorKeys.invalidRequest,
  );
}

/// Together Realtime streaming adapter using OpenAI-compatible event names.
///
/// Together's `/v1/realtime` WebSocket consumes 16 kHz PCM16 little-endian
/// audio, selected by the documented format name `pcm_s16le_16000` in both the
/// handshake query string and `session.update` (see `docs.together.ai`;
/// Together does not use OpenAI's 24 kHz `pcm16` format). The handshake also
/// carries `OpenAI-Beta: realtime=v1`. Audio is appended as base64 chunks
/// through `input_audio_buffer.append`, and the adapter waits for
/// `conversation.item.input_audio_transcription.completed` after the
/// close-time buffer commit.
class AsrTogetherRealtimeAdapter implements AsrProviderAdapter {
  const AsrTogetherRealtimeAdapter();

  static const String defaultBaseUrl = 'wss://api.together.ai';
  static const String defaultPath = '/v1/realtime';

  /// Together Realtime PCM16 input format (16 kHz mono little-endian).
  static const String inputAudioFormat = 'pcm_s16le_16000';

  @override
  String get id => AsrProviderIds.togetherRealtime;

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
    final uri = resolveCloudWsEndpoint(
      profile,
      defaultBaseUrl: defaultBaseUrl,
      defaultPath: defaultPath,
      query: <String, String>{
        if (model.isNotEmpty) 'model': model,
        'input_audio_format': AsrTogetherRealtimeAdapter.inputAudioFormat,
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
    final model = cloudField(profile.model);
    if (model.isEmpty || secret.apiKey.trim().isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    return _TogetherRealtimeSession(
      uri: buildEndpoint(profile),
      apiKey: secret.apiKey,
      model: model,
      timeout: Duration(milliseconds: profile.timeoutMs.clamp(1000, 120000)),
      out: out,
    );
  }
}

class _TogetherRealtimeSession implements AsrCancellableStreamSession {
  _TogetherRealtimeSession({
    required this.uri,
    required this.apiKey,
    required this.model,
    required this.timeout,
    required this.out,
  }) {
    _connectFuture = _connect();
  }

  static const int _frameBytes = 3200; // 100 ms @ 16 kHz PCM16 mono.
  // Bound audio buffered before the handshake completes (30 s @ 16 kHz PCM16).
  static const int _maxPendingAudioBytes = 16000 * 2 * 30;

  final Uri uri;
  final String apiKey;
  final String model;
  final Duration timeout;
  final AsrStreamOutput out;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final Completer<void> _committed = Completer<void>();
  final CloudPcmQueue _audio = CloudPcmQueue(maxBytes: _maxPendingAudioBytes);
  late final Future<void> _connectFuture;
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Future<void>? _closeFuture;

  bool _closing = false;
  bool _closed = false;
  bool _failed = false;
  bool _finalEmitted = false;
  bool _readyEmitted = false;
  bool _commitSent = false;
  bool _receivedAudio = false;
  String _committedText = '';
  String _deltaText = '';

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        bearer: apiKey,
        headers: const <String, String>{'OpenAI-Beta': 'realtime=v1'},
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
          if (!_committed.isCompleted) _committed.complete();
        },
      );
      connection.sendText(<String, Object?>{
        'type': 'session.update',
        'session': <String, Object?>{
          'modalities': <String>['text'],
          // Together `/v1/realtime` uses 16 kHz PCM16 LE named
          // `pcm_s16le_16000` per docs.together.ai (not OpenAI's 24 kHz pcm16).
          'input_audio_format': AsrTogetherRealtimeAdapter.inputAudioFormat,
          'input_audio_transcription': <String, Object?>{'model': model},
          'turn_detection': null,
        },
      });
      _drainAudio();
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
    if (!_committed.isCompleted) _committed.complete();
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
    if (type == 'conversation.item.input_audio_transcription.delta') {
      final delta = map['delta'];
      if (delta is String && delta.isNotEmpty) {
        _deltaText = '$_deltaText$delta';
        _emitPartial('$_committedText$_deltaText');
      }
      return;
    }
    if (type == 'conversation.item.input_audio_transcription.completed') {
      final transcript = map['transcript'];
      if (transcript is String && transcript.trim().isNotEmpty) {
        _committedText = _join(_committedText, transcript.trim());
      }
      _deltaText = '';
      if (_committedText.isNotEmpty) _emitPartial(_committedText);
      if (_closing && !_committed.isCompleted) _committed.complete();
      return;
    }
    if (type == 'conversation.item.input_audio_transcription.failed') {
      final error = map['error'];
      final mapError = error is Map ? Map<String, dynamic>.from(error) : null;
      _fail(
        mapTogetherRealtimeError(
          code: mapError?['code'] ?? mapError?['type'],
          message: '${mapError?['message'] ?? ''}',
        ),
      );
      return;
    }
    if (type == 'error') {
      final error = map['error'];
      final mapError = error is Map ? Map<String, dynamic>.from(error) : null;
      _fail(
        mapTogetherRealtimeError(
          code: mapError?['code'] ?? mapError?['type'] ?? map['code'],
          message: '${mapError?['message'] ?? map['message'] ?? ''}',
        ),
      );
    }
  }

  String _join(String prefix, String suffix) {
    if (prefix.isEmpty) return suffix;
    if (suffix.isEmpty) return prefix;
    return '$prefix $suffix';
  }

  void _sendAudioFrame(Uint8List frame) {
    if (_connection == null || _failed || _closed) return;
    _receivedAudio = true;
    _connection!.sendText(<String, Object?>{
      'type': 'input_audio_buffer.append',
      'audio': base64Encode(frame),
    });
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
    if (!_committed.isCompleted) _committed.complete();
    _audio.clear();
    await _dispose();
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
      _drainAudio();
      final residual = _audio.takeRemaining();
      if (residual.isNotEmpty) _sendAudioFrame(residual);
      if (!_commitSent && (_receivedAudio || _committedText.isNotEmpty || _deltaText.isNotEmpty)) {
        _commitSent = true;
        _connection!.sendText(
          const <String, Object?>{'type': 'input_audio_buffer.commit'},
        );
        if (!_committed.isCompleted) {
          try {
            await _committed.future.timeout(timeout);
          } on TimeoutException {
            // Bounded fallback below uses accumulated partial/completed text.
          }
        }
      }
    }
    if (!_failed) {
      final text = _committedText.isNotEmpty
          ? _committedText
          : _deltaText;
      _emitFinal(text);
    }
    await _dispose();
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _dispose() async {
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
    if (!_committed.isCompleted) _committed.complete();
  }
}
