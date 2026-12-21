import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'cloud_adapter_support.dart';

/// Maps DashScope error codes to structured provider errors without copying
/// raw server messages.
AsrProviderError mapDashscopeError({
  Object? code,
  int? status,
  String? message,
}) {
  final rawCode = code?.toString().trim();
  final rawMessage = message?.trim() ?? '';
  final lower = '${rawCode ?? ''} $rawMessage'.toLowerCase();
  final providerCode = sanitizeAsrProviderCode(rawCode ?? status?.toString());
  if (lower.contains('invalidapikey') ||
      lower.contains('unauthorized') ||
      lower.contains('forbidden') ||
      lower.contains('authentication') ||
      lower.contains('accessdenied')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (lower.contains('throttl') ||
      lower.contains('quota') ||
      lower.contains('ratelimit') ||
      lower.contains('rate limit') ||
      lower.contains('flowcontrol') ||
      status == 429) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.quota,
      retryable: true,
    );
  }
  if (lower.contains('timeout')) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.timeout,
      retryable: true,
    );
  }
  if (lower.contains('internalerror') ||
      lower.contains('serviceunavailable') ||
      lower.contains('server')) {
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

/// Alibaba DashScope Paraformer realtime adapter.
///
/// The workspace-specific `baseUrl` is mandatory. The duplex session performs
/// `run-task` in `header.action`, waits for `task-started`, sends 100 ms raw
/// PCM16 frames, and finishes with `finish-task`; the final transcript is
/// emitted after `task-finished`.
class AsrDashscopeParaformerAdapter implements AsrProviderAdapter {
  const AsrDashscopeParaformerAdapter();

  static const String defaultPath = '/api-ws/v1/inference';

  @override
  String get id => AsrProviderIds.dashscopeParaformer;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: false,
    supportsStream: true,
    hasHealthProbe: false,
    fileViaStream: false,
    requiresBaseUrl: true,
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
    final uri = resolveRequiredWsEndpoint(profile, defaultPath: defaultPath);
    if (uri == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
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
    if (profile.baseUrl.trim().isEmpty ||
        profile.model.trim().isEmpty ||
        secret.apiKey.trim().isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    return _DashscopeParaformerSession(
      uri: buildEndpoint(profile),
      apiKey: secret.apiKey,
      model: profile.model.trim(),
      language: profile.language.trim(),
      timeout: Duration(milliseconds: profile.timeoutMs.clamp(1000, 120000)),
      out: out,
    );
  }
}

class _DashscopeParaformerSession implements AsrCancellableStreamSession {
  _DashscopeParaformerSession({
    required this.uri,
    required this.apiKey,
    required this.model,
    required this.language,
    required this.timeout,
    required this.out,
  }) : taskId = newProviderTaskId() {
    _connectFuture = _connect();
  }

  static const int _frameBytes = 3200; // 100 ms @ 16 kHz PCM16 mono.
  // Bound audio buffered before task-started (30 s @ 16 kHz PCM16).
  static const int _maxPendingAudioBytes = 16000 * 2 * 30;

  final Uri uri;
  final String apiKey;
  final String model;
  final String language;
  final Duration timeout;
  final AsrStreamOutput out;
  final String taskId;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final Completer<void> _started = Completer<void>();
  final Completer<void> _finished = Completer<void>();
  final CloudPcmQueue _audio = CloudPcmQueue(maxBytes: _maxPendingAudioBytes);
  final Map<String, String> _sentences = <String, String>{};
  final List<String> _sentenceOrder = <String>[];
  late final Future<void> _connectFuture;
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Future<void>? _closeFuture;

  bool _closing = false;
  bool _closed = false;
  bool _failed = false;
  bool _finalEmitted = false;
  bool _readyEmitted = false;
  bool _finishSent = false;

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        bearer: apiKey,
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
          if (!_finished.isCompleted) _finished.complete();
        },
      );
      connection.sendText(<String, Object?>{
        'header': <String, Object?>{
          'action': 'run-task',
          'task_id': taskId,
          'streaming': 'duplex',
        },
        'payload': <String, Object?>{
          'task_group': 'audio',
          'task': 'asr',
          'function': 'recognition',
          'model': model,
          'parameters': <String, Object?>{
            'format': 'pcm',
            'sample_rate': 16000,
            if (language.isNotEmpty) 'language_hints': <String>[language],
          },
          'input': <String, Object?>{},
        },
      });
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
    if (!_started.isCompleted) _started.complete();
    if (!_finished.isCompleted) _finished.complete();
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
    final headerRaw = map['header'];
    final header = headerRaw is Map
        ? Map<String, dynamic>.from(headerRaw)
        : <String, dynamic>{};
    final event = header['event'] ?? header['action'];
    if (event == 'task-started') {
      if (!_started.isCompleted) _started.complete();
      _emitReady();
      _drainAudio();
      return;
    }
    if (event == 'task-failed') {
      _fail(
        mapDashscopeError(
          code: header['error_code'] ?? header['code'],
          message: '${header['error_message'] ?? ''}',
          status: header['status_code'] is int ? header['status_code'] : null,
        ),
      );
      return;
    }
    if (event == 'result-generated' || event == 'result') {
      _consumeSentence(map['payload']);
      return;
    }
    if (event == 'task-finished') {
      _consumeSentence(map['payload']);
      if (!_finished.isCompleted) _finished.complete();
      if (!_closing && _readyEmitted) {
        _emitFinal(_combinedText());
      }
    }
  }

  void _consumeSentence(Object? payloadRaw) {
    if (payloadRaw is! Map) return;
    final payload = Map<String, dynamic>.from(payloadRaw);
    final output = payload['output'];
    if (output is! Map) return;
    final outputMap = Map<String, dynamic>.from(output);
    final sentenceRaw = outputMap['sentence'];
    String? text;
    String id = '${_sentenceOrder.length}';
    if (sentenceRaw is Map) {
      final sentence = Map<String, dynamic>.from(sentenceRaw);
      final rawText = sentence['text'];
      if (rawText is String) text = rawText;
      final rawId = sentence['sentence_id'] ?? sentence['id'];
      if (rawId != null) id = rawId.toString();
    } else if (outputMap['text'] is String) {
      text = outputMap['text'] as String;
    }
    if (text == null) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (!_sentenceOrder.contains(id)) _sentenceOrder.add(id);
    _sentences[id] = trimmed;
    _emitPartial(_combinedText());
  }

  String _combinedText() {
    if (_sentenceOrder.isEmpty) return '';
    final buffer = StringBuffer();
    for (final id in _sentenceOrder) {
      final value = _sentences[id];
      if (value == null || value.isEmpty) continue;
      buffer.write(value);
    }
    return buffer.toString();
  }

  void _drainAudio() {
    if (_connection == null || _failed || _closed) return;
    while (_audio.length >= _frameBytes) {
      final frame = _audio.take(_frameBytes);
      _connection!.sendBytes(frame);
    }
  }

  void _flushResidual() {
    if (_connection == null || _failed || _closed) return;
    if (_audio.isNotEmpty && _started.isCompleted) {
      _connection!.sendBytes(_audio.takeRemaining());
    }
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || _closing || _failed || chunk.isEmpty) return;
    _audio.add(chunk);
    if (_started.isCompleted) _drainAudio();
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
    if (!_started.isCompleted) _started.complete();
    if (!_finished.isCompleted) _finished.complete();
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
    if (!_failed && !_started.isCompleted && _connection != null) {
      try {
        await _started.future.timeout(timeout);
      } on TimeoutException {
        _fail(
          const AsrProviderError(
            kind: AsrProviderErrorKind.timeout,
            userMessageKey: AsrErrorKeys.timeout,
            retryable: true,
          ),
        );
      }
    }
    if (!_failed && !_finishSent && _connection != null) {
      _flushResidual();
      _finishSent = true;
      _connection!.sendText(<String, Object?>{
        'header': <String, Object?>{
          'action': 'finish-task',
          'task_id': taskId,
          'streaming': 'duplex',
        },
        'payload': <String, Object?>{
          'input': <String, Object?>{},
        },
      });
      if (!_finished.isCompleted) {
        try {
          await _finished.future.timeout(timeout);
        } on TimeoutException {
          // Bounded fallback below uses the accumulated sentence text.
        }
      }
    }
    if (!_failed) {
      _emitFinal(_combinedText());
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
    if (!_started.isCompleted) _started.complete();
    if (!_finished.isCompleted) _finished.complete();
  }
}
