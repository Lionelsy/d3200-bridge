import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';

/// Built-in OpenAI-compatible adapter (batch multipart plus local `/v1/stream`).
class AsrOpenAiAdapter implements AsrProviderAdapter {
  const AsrOpenAiAdapter();

  static const String defaultBaseUrl = 'https://api.openai.com';
  static const String fieldProfileOpenAi = 'openai';
  static const String fieldProfileMinimal = 'minimal';
  static const String fieldProfileTogether = 'together';
  static const String fieldProfileMistral = 'mistral';
  static const String languageFieldOption = 'languageField';
  static const String languageFieldArray = 'languages[]';

  @override
  String get id => AsrProviderIds.openAi;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: true,
    supportsStream: true,
    hasHealthProbe: true,
  );

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'apiKey': AsrSecretMode(required: <String>{AsrSecretFields.apiKey}),
      AsrSecretSchema.authModeNone: AsrSecretMode(),
    },
    defaultMode: 'apiKey',
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) =>
      AsrPreparationPlan.healthAndModels;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) {
    final baseUrl = profile.baseUrl.trim().isEmpty
        ? defaultBaseUrl
        : profile.baseUrl;
    final endpoint = AsrEndpoint.tryParse(baseUrl);
    if (endpoint == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    final model = sanitizeAsrMultipartField(profile.model);
    final language = sanitizeAsrMultipartField(profile.language);
    final fieldProfile =
        profile.optionString('fieldProfile') ?? fieldProfileOpenAi;
    final fields = <String, String>{};
    final languageField = profile.optionString(languageFieldOption);
    switch (fieldProfile) {
      case fieldProfileMinimal:
        if (model.isNotEmpty) fields['model'] = model;
      case fieldProfileTogether:
        fields['response_format'] = 'json';
        if (model.isNotEmpty) fields['model'] = model;
        fields['language'] = language.isEmpty ? 'auto' : language;
      case fieldProfileMistral:
        if (model.isNotEmpty) fields['model'] = model;
        if (language.isNotEmpty) fields['language'] = language;
      case fieldProfileOpenAi:
      default:
        fields['response_format'] = 'json';
        if (model.isNotEmpty) fields['model'] = model;
        if (language.isNotEmpty) {
          fields[languageField == languageFieldArray
              ? languageFieldArray
              : 'language'] = language;
        }
    }
    final payload = buildAsrMultipart(wavBytes: wav16k, fields: fields);
    final headers = <String, String>{};
    final noAuth = secretSchema.resolveModeName(profile) ==
        AsrSecretSchema.authModeNone;
    if (!noAuth && secret.apiKey.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${secret.apiKey}';
    }
    return AsrBatchRequest(
      method: 'POST',
      uri: endpoint.transcriptionsUri,
      headers: headers,
      contentType: payload.contentType,
      bodyBytes: payload.bodyBytes,
    );
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status < 200 || status >= 300) {
      throw AsrProviderException(
        mapOpenAiHttpError(status: status, body: body),
      );
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['text'] is String) {
        return (decoded['text'] as String).trim();
      }
    } catch (_) {
      // Tolerate plain text responses despite response_format=json.
    }
    return body.trim();
  }

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) {
    final baseUrl = profile.baseUrl.trim().isEmpty
        ? defaultBaseUrl
        : profile.baseUrl;
    final endpoint = AsrEndpoint.tryParse(baseUrl);
    if (endpoint == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    return openStreamWithContext(profile, secret, out);
  }

  /// Same as [openStream] with the live take's token/fileId so the local
  /// `/v1/stream` protocol can include them in the mandatory `start` frame.
  AsrStreamSession openStreamWithContext(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out, {
    int token = 0,
    int? fileId,
  }) {
    final baseUrl = profile.baseUrl.trim().isEmpty
        ? defaultBaseUrl
        : profile.baseUrl;
    final endpoint = AsrEndpoint.tryParse(baseUrl);
    if (endpoint == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    final noAuth = secretSchema.resolveModeName(profile) ==
        AsrSecretSchema.authModeNone;
    return _OpenAiStreamSession(
      uri: endpoint.streamUri(
        model: profile.model,
        language: profile.language,
      ),
      bearer: noAuth || secret.apiKey.isEmpty ? null : secret.apiKey,
      timeout: Duration(milliseconds: profile.timeoutMs),
      out: out,
      token: token,
      fileId: fileId,
    );
  }
}

/// Maps OpenAI-compatible HTTP statuses to structured provider errors.
/// The response body is never copied into user-facing text.
AsrProviderError mapOpenAiHttpError({
  required int status,
  String? body,
  String? providerCode,
}) {
  final code = providerCode ?? _extractProviderCode(body);
  switch (status) {
    case 401:
    case 403:
      return AsrProviderError(
        kind: AsrProviderErrorKind.auth,
        httpStatus: status,
        providerCode: code,
        userMessageKey: AsrErrorKeys.auth,
      );
    case 408:
      return AsrProviderError(
        kind: AsrProviderErrorKind.timeout,
        httpStatus: status,
        providerCode: code,
        userMessageKey: AsrErrorKeys.timeout,
        retryable: true,
      );
    case 413:
      return AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        httpStatus: status,
        providerCode: code,
        userMessageKey: AsrErrorKeys.chunkTooLarge,
      );
    case 429:
      return AsrProviderError(
        kind: AsrProviderErrorKind.quota,
        httpStatus: status,
        providerCode: code,
        userMessageKey: AsrErrorKeys.quota,
        retryable: true,
      );
    default:
      if (status >= 500) {
        return AsrProviderError(
          kind: AsrProviderErrorKind.server,
          httpStatus: status,
          providerCode: code,
          userMessageKey: AsrErrorKeys.server,
          retryable: true,
        );
      }
      return AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        httpStatus: status,
        providerCode: code,
        userMessageKey: AsrErrorKeys.invalidRequest,
      );
  }
}

String? _extractProviderCode(String? body) {
  if (body == null || body.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return null;
    final error = decoded['error'];
    if (error is Map) {
      final code = sanitizeAsrProviderCode(error['code']);
      if (code != null) return code;
    }
    return sanitizeAsrProviderCode(decoded['code']);
  } catch (_) {
    // Error bodies may be HTML/plain text; never propagate them.
  }
  return null;
}

class _OpenAiStreamSession implements AsrCancellableStreamSession {
  _OpenAiStreamSession({
    required this.uri,
    required this.bearer,
    required this.timeout,
    required this.out,
    required this.token,
    required this.fileId,
  }) {
    _connectFuture = _connect();
  }

  final Uri uri;
  final String? bearer;
  final Duration timeout;
  final AsrStreamOutput out;
  final int token;
  final int? fileId;
  late final Future<void> _connectFuture;
  final StreamController<AsrStreamEvent> _events =
      StreamController<AsrStreamEvent>.broadcast();
  final BytesBuilder _pendingAudio = BytesBuilder(copy: false);
  AsrWebSocketConnection? _connection;
  StreamSubscription<Object?>? _subscription;
  Timer? _closeTimer;
  Completer<void>? _finalCompleter;
  Future<void>? _closeFuture;
  bool _closed = false;
  bool _closing = false;
  bool _started = false;
  bool _readyEmitted = false;
  bool _finalReceived = false;
  String _prefix = '';
  String _lastPartial = '';

  @override
  Stream<AsrStreamEvent> get events => _events.stream;

  Future<void> _connect() async {
    try {
      final connection = await AsrWebSocketConnection.connect(
        uri,
        bearer: bearer,
        timeout: timeout,
      );
      if (_closed) {
        await connection.close();
        return;
      }
      _connection = connection;
      _subscription = connection.messages.listen(
        _onMessage,
        onError: (Object error) {
          if (!_finalReceived && !_closed) {
            _emitError(
              AsrProviderError(
                kind: AsrProviderErrorKind.network,
                userMessageKey: AsrErrorKeys.network,
                retryable: true,
              ),
            );
          }
        },
        onDone: () {
          if (!_closed && !_closing && !_finalReceived) {
            _emitError(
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
      connection.sendText(<String, Object?>{
        'type': 'start',
        'token': token,
        if (fileId != null) 'fileId': fileId,
      });
      _started = true;
      _emitReadyOnce();
      final buffered = _pendingAudio.takeBytes();
      if (buffered.isNotEmpty) connection.sendBytes(buffered);
    } on AsrTransportException catch (error) {
      final kind = error.isAuth
          ? AsrProviderErrorKind.auth
          : error.kind == AsrTransportFailure.timeout
          ? AsrProviderErrorKind.timeout
          : AsrProviderErrorKind.network;
      final key = switch (kind) {
        AsrProviderErrorKind.auth => AsrErrorKeys.auth,
        AsrProviderErrorKind.timeout => AsrErrorKeys.timeout,
        _ => AsrErrorKeys.network,
      };
      _emitError(
        AsrProviderError(
          kind: kind,
          httpStatus: error.statusCode,
          userMessageKey: key,
          retryable: error.isRetryable,
        ),
      );
    } catch (_) {
      _emitError(
        const AsrProviderError(
          kind: AsrProviderErrorKind.network,
          userMessageKey: AsrErrorKeys.network,
          retryable: true,
        ),
      );
    }
  }

  void _emitReadyOnce() {
    if (_readyEmitted) return;
    _readyEmitted = true;
    out.onReady?.call();
    if (!_events.isClosed) _events.add(const AsrStreamEvent.ready());
  }

  void _onMessage(Object? data) {
    if (_closed || data is! String) return;
    AsrServerMessage? message;
    try {
      message = AsrServerMessage.tryParse(jsonDecode(data));
    } catch (_) {
      message = null;
    }
    if (message == null) return;
    switch (message.type) {
      case 'ready':
        _emitReadyOnce();
      case 'partial':
        final text = (message.text ?? '').trim();
        if (text.isEmpty) return;
        if (text.startsWith(_prefix)) {
          _lastPartial = text.substring(_prefix.length);
        } else {
          _lastPartial = text;
        }
        out.onPartial?.call(_lastPartial);
        if (!_events.isClosed) {
          _events.add(AsrStreamEvent.partial(_lastPartial));
        }
      case 'final':
        final combined = _appendFinal(message.text ?? '');
        _prefix = combined;
        _lastPartial = '';
        _finalReceived = true;
        out.onFinal?.call(combined);
        if (!_events.isClosed) {
          _events.add(AsrStreamEvent.finalText(combined));
        }
        final waiter = _finalCompleter;
        if (waiter != null && !waiter.isCompleted) waiter.complete();
      case 'error':
        _emitError(
          AsrProviderError(
            kind: AsrProviderErrorKind.unknown,
            providerCode: sanitizeAsrProviderCode(message.code),
            userMessageKey: AsrErrorKeys.unknown,
          ),
        );
        final waiter = _finalCompleter;
        if (waiter != null && !waiter.isCompleted) waiter.complete();
    }
  }

  String _appendFinal(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return _prefix;
    if (text.startsWith(_prefix)) return text;
    return '$_prefix$text';
  }

  void _emitError(AsrProviderError error) {
    out.onError?.call(error);
    if (!_events.isClosed) _events.add(AsrStreamEvent.error(error));
  }

  @override
  void sendPcm16(Uint8List chunk) {
    if (_closed || chunk.isEmpty) return;
    final connection = _connection;
    if (connection != null && connection.isOpen && _started) {
      connection.sendBytes(chunk);
    } else {
      _pendingAudio.add(chunk);
    }
  }

  @override
  Future<void> close() {
    _closeFuture ??= _closeInternal();
    return _closeFuture!;
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    _closing = true;
    _closeTimer?.cancel();
    _closeTimer = null;
    _pendingAudio.clear();
    final waiter = _finalCompleter;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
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
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _closeInternal() async {
    if (_closed) return;
    _closing = true;
    // Wait (bounded) for an in-flight handshake so audio buffered during it is
    // flushed and a stop sent instead of tearing the socket down prematurely.
    try {
      await _connectFuture.timeout(timeout);
    } catch (_) {}
    if (_closed) return;
    final connection = _connection;
    if (connection != null && connection.isOpen && _started) {
      final pending = _pendingAudio.takeBytes();
      if (pending.isNotEmpty) {
        try {
          connection.sendBytes(pending);
        } catch (_) {}
      }
      final completer = _finalCompleter ??= Completer<void>();
      try {
        connection.sendText(<String, Object?>{'type': 'stop', 'token': token});
      } catch (_) {
        if (!completer.isCompleted) completer.complete();
      }
      if (!_finalReceived && !completer.isCompleted) {
        try {
          await completer.future.timeout(timeout);
        } on TimeoutException {
          // The caller's finalTimeout/take path handles a missing server final.
        }
      }
    }
    _closeTimer?.cancel();
    _closeTimer = null;
    await _subscription?.cancel();
    _subscription = null;
    await connection?.close();
    _connection = null;
    _closed = true;
    await _events.close();
  }
}
