import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../l10n/app_l10n.dart';
import 'asr_local_transcription.dart' show LocalTranscriptionFailure;
import 'asr_provider_adapter.dart';
import 'asr_secret_bundle.dart';

/// Whether an ASR API key can be placed verbatim in an HTTP header value.
///
/// Header values must be visible ASCII without spaces or control characters;
/// anything else makes `dart:io` throw a [FormatException] whose text embeds
/// the key. Callers validate before constructing a request so that raw header
/// exception text never reaches logs, health details or the UI.
bool isAsrKeyHeaderSafe(String apiKey) {
  if (apiKey.isEmpty) return false;
  for (final unit in apiKey.codeUnits) {
    if (unit < 0x21 || unit > 0x7E) return false;
  }
  return true;
}

/// User-facing rejection for an API key entered or submitted in a form.
///
/// Retained as the Chinese default constant for const-initializer callers;
/// localized paths read [AppL10n.current.asrSecretInvalidKeyFormat].
const String asrInvalidKeyMessage =
    'API Key 格式无效：不能包含空格、换行或非 ASCII 字符，请重新输入';

/// User-facing rejection for an invalid API key already present in storage.
String get asrInvalidStoredKeyMessage =>
    AppL10n.current.asrSecretInvalidStoredKey;

final RegExp _asrHeaderBlockPattern = RegExp(
  r'(?:FormatException:[ \t]*)?Invalid HTTP header field value:(?!\s*<redacted>)[^\r\n]*(?:\r?\n(?!\d{4}-\d{2}-\d{2}T)[^\r\n]*){0,8}?\r?\n[ \t]*\^[ \t]*(?=\r?\n|$)',
);
final RegExp _asrHeaderLinePattern = RegExp(
  r'(?:FormatException:[ \t]*)?Invalid HTTP header field value:(?!\s*<redacted>)[^\r\n]*',
);
final RegExp _asrAuthorizationPattern = RegExp(
  r'authorization[ \t]*:[ \t]*[^\r\n]*',
  caseSensitive: false,
);
final RegExp _asrBearerPattern = RegExp(
  r'\bbearer\b[ \t]*(?:"[^"\r\n]*"|[^\r\n]*)?',
  caseSensitive: false,
);
final RegExp _asrAuthSchemePattern = RegExp(
  r'\b(?:basic|token)\b[ \t]+(?:"[^"\r\n]*"|[A-Za-z0-9._~+/=-]{6,})',
  caseSensitive: false,
);
final RegExp _asrSkPrefixPattern = RegExp(
  r'''(?<![A-Za-z0-9])sk-[^\s"'\\\r\n<>]*''',
  caseSensitive: false,
);
final RegExp _asrFormatExceptionWord = RegExp(
  r'FormatException',
  caseSensitive: false,
);
final RegExp _asrInvalidHeaderPhrase = RegExp(
  r'Invalid HTTP header field value',
  caseSensitive: false,
);
final RegExp _asrAuthorizationWord = RegExp(
  r'\bauthorization\b(?!\s*=)',
  caseSensitive: false,
);
final RegExp _asrUrlUserInfoPattern = RegExp(
  r'(https?|wss?|ftp)://(?!<redacted>@)[^/\s?#@]+@',
  caseSensitive: false,
);
final RegExp _asrProviderHeaderPattern = RegExp(
  r'''\b(x-api-access-key|x-api-app-key|x-api-resource-id|x-api-key|xi-api-key)\b["']?[ \t]*[:=](?![ \t]*<redacted>)[ \t]*[^\r\n]*''',
  caseSensitive: false,
);
final RegExp _asrSensitiveQueryPattern = RegExp(
  r'''([?&](?:%61uthorization|authorization|signature|signa|token|apiSecret|api_secret|accessToken|access_token|apiKey|api_key|appid|app_id|auth|key|x-amz-signature|x-amz-credential|x-amz-security-token|ossaccesskeyid)=)(?!<redacted>)([^&#\s"']*)''',
  caseSensitive: false,
);
final RegExp _asrSensitiveAssignmentPattern = RegExp(
  r'''\b(apiSecret|api_secret|accessToken|access_token|apiKey|api_key|x-api-access-key|x-api-app-key|x-api-key|xi-api-key)\b["']?[ \t]*[:=](?![ \t]*<redacted>)[ \t]*[^\r\n]*''',
  caseSensitive: false,
);
final RegExp _asrBearerWord = RegExp(r'\bbearer\b', caseSensitive: false);

/// Masks sensitive query-string parameters (iFlytek signed URLs carry
/// `authorization`, `signature`, `signa` and token values in the query).
String redactAsrUrlQuery(String text) => text.replaceAllMapped(
  _asrSensitiveQueryPattern,
  (match) => '${match.group(1)}<redacted>',
);

/// Alias used by callers that describe the input as a signed URL.
String redactAsrSignedUrl(String text) => redactAsrUrlQuery(text);

/// Removes API keys, bearer headers and raw header-validation exception text
/// from a message destined for logs, health details, diagnostics or the UI.
///
/// Ordinary error text is preserved so existing user-facing diagnostics keep
/// their information. When [secret] is available its exact value (and, for
/// keys containing line breaks, each non-trivial line) is also replaced.
String redactAsrSecretText(
  String text, {
  String? secret,
  Iterable<String> secrets = const <String>[],
  AsrSecretBundle? bundle,
}) {
  var result = text;
  if (result.isEmpty) return result;

  result = result.replaceAllMapped(_asrHeaderBlockPattern, (_) => '<redacted>');
  result = result.replaceAllMapped(_asrHeaderLinePattern, (_) => '<redacted>');
  result = result.replaceAllMapped(
    _asrUrlUserInfoPattern,
    (match) => '${match.group(1)}://<redacted>@',
  );
  result = result.replaceAllMapped(
    _asrAuthorizationPattern,
    (_) => '<redacted>',
  );
  result = result.replaceAllMapped(
    _asrSensitiveQueryPattern,
    (match) => '${match.group(1)}<redacted>',
  );
  result = result.replaceAllMapped(
    _asrProviderHeaderPattern,
    (match) => '${match.group(1)}: <redacted>',
  );
  result = result.replaceAllMapped(
    _asrSensitiveAssignmentPattern,
    (match) => '${match.group(1)}: <redacted>',
  );

  final rawSecrets = <String>{
    ?secret,
    ...secrets,
    if (bundle != null) ...bundle.values,
  };
  final candidates = <String>{};
  for (final raw in rawSecrets) {
    final rawSecret = raw.trim();
    // Very short values (for example a 1-char appId) would corrupt ordinary
    // log text if replaced globally; the pattern rules above still cover
    // their labelled forms.
    if (rawSecret.length < 4) continue;
    candidates.add(rawSecret);
    final queryEncoded = Uri.encodeQueryComponent(rawSecret);
    if (queryEncoded.isNotEmpty) candidates.add(queryEncoded);
    try {
      final encoded = jsonEncode(rawSecret);
      if (encoded.length >= 2) {
        candidates.add(encoded.substring(1, encoded.length - 1));
      }
    } catch (_) {}
    for (final line in rawSecret.split(RegExp(r'[\r\n]+'))) {
      final trimmed = line.trim();
      if (trimmed.length >= 4) {
        candidates.add(trimmed);
        try {
          final encoded = jsonEncode(trimmed);
          if (encoded.length >= 2) {
            candidates.add(encoded.substring(1, encoded.length - 1));
          }
        } catch (_) {}
      }
    }
  }
  final sorted = candidates.where((value) => value.isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final candidate in sorted) {
    result = result.replaceAll(candidate, '<redacted>');
  }

  result = result.replaceAllMapped(_asrBearerPattern, (_) => '<redacted>');
  result = result.replaceAllMapped(_asrAuthSchemePattern, (_) => '<redacted>');
  result = result.replaceAllMapped(_asrSkPrefixPattern, (_) => '<redacted>');
  result = result.replaceAll(_asrInvalidHeaderPhrase, '<redacted>');
  result = result.replaceAll(_asrFormatExceptionWord, '<redacted>');
  result = result.replaceAll(_asrAuthorizationWord, '<redacted>');
  result = result.replaceAll(_asrBearerWord, '<redacted>');
  return result;
}

/// Redacts every non-empty field of [bundle] from [text].
String redactAsrSecretBundleText(String text, AsrSecretBundle bundle) =>
    redactAsrSecretText(text, bundle: bundle);

/// Classified transport failure. The service maps these onto health and error
/// events; nothing in here ever blocks the recording path.
enum AsrTransportFailure { network, timeout, http, auth }

/// Structured WebSocket handshake failure detail, independent of the active
/// locale, so ASR health notes can be re-rendered after a locale switch.
enum AsrWebSocketFailureKind {
  httpStatus,
  timeout,
  cannotConnect,
  handshakeFailed,
  invalidKeyFormat,
}

class AsrTransportException implements Exception {
  const AsrTransportException(
    this.kind,
    this.message, {
    this.statusCode,
    this.retryAfter,
    this.permanent = false,
    this.wsFailureKind,
    this.wsFailureDetail,
  });

  final AsrTransportFailure kind;
  final String message;
  final int? statusCode;

  /// Server-provided delay from a `Retry-After` header, when present.
  final Duration? retryAfter;

  /// Permanent failures (TLS handshake, closed client) are never retried.
  final bool permanent;

  /// Structured WebSocket failure kind, when this exception came from a
  /// handshake. Null for HTTP/batch errors and manually constructed errors.
  final AsrWebSocketFailureKind? wsFailureKind;

  /// Raw (redacted) detail substituted into the localized WebSocket template.
  final String? wsFailureDetail;

  bool get isAuth => kind == AsrTransportFailure.auth;

  bool get isRetryable {
    switch (kind) {
      case AsrTransportFailure.auth:
        return false;
      case AsrTransportFailure.http:
        final code = statusCode;
        if (code == null) return false;
        return code == 408 || code == 429 || code >= 500;
      case AsrTransportFailure.network:
        return !permanent;
      case AsrTransportFailure.timeout:
        return true;
    }
  }

  @override
  String toString() => 'AsrTransportException($kind, $statusCode): $message';
}

/// Cooperative cancellation token for one in-flight request.
class AsrRequestAbort {
  final Completer<void> _completer = Completer<void>();

  bool get isAborted => _completer.isCompleted;

  Future<void> get whenAborted => _completer.future;

  void abort() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// Thrown when an in-flight request was cancelled through [AsrRequestAbort].
class AsrRequestCancelledException implements Exception {
  const AsrRequestCancelledException();

  @override
  String toString() => 'AsrRequestCancelledException';
}

/// One HTTP response. Non-2xx statuses are returned rather than thrown so the
/// probe can distinguish `/health` 404 (fallback to `/v1/models`) from a
/// network failure.
@immutable
class AsrHttpResult {
  const AsrHttpResult({
    required this.statusCode,
    required this.body,
    this.headers = const <String, String>{},
  });

  final int statusCode;
  final Uint8List body;

  /// Response headers with lower-cased names (last/joined values).
  final Map<String, String> headers;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  String get text {
    try {
      return utf8.decode(body);
    } catch (_) {
      return utf8.decode(body, allowMalformed: true);
    }
  }

  Map<String, dynamic>? get json {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}

/// Small HTTP client used only by the ASR service.
///
/// Uses `dart:io` directly (no third-party dependency). Requests send
/// `Authorization: Bearer` only when a non-empty bearer key is configured
/// (anonymous local services omit the header), and bodies carry an explicit
/// `Content-Length`; the key is never placed in a URL query string.
class AsrHttpClient {
  AsrHttpClient({
    HttpClient? client,
    this.maxResponseBytes = 8 * 1024 * 1024,
    this.defaultInactivityTimeout = const Duration(seconds: 10),
  }) : _client =
           client ??
           (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  final HttpClient _client;
  final int maxResponseBytes;
  final Duration defaultInactivityTimeout;
  bool _closed = false;

  static String get _timeoutOpen => AppL10n.current.asrErrorTimeoutOpen;
  static String get _timeoutRequest => AppL10n.current.asrErrorTimeoutRequest;
  static String get _timeoutResponse => AppL10n.current.asrErrorTimeoutResponse;
  static String get _timeoutBody => AppL10n.current.asrErrorTimeoutBody;

  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final stopwatch = Stopwatch()..start();
    final request = await _open(
      'GET',
      uri,
      bearer: bearer,
      timeout: _remaining(stopwatch, timeout),
    );
    final response = await _closeRequest(
      request,
      _remaining(stopwatch, timeout),
    );
    final body = await _readBody(
      response,
      stopwatch,
      timeout,
      inactivityTimeout: defaultInactivityTimeout,
    );
    return AsrHttpResult(statusCode: response.statusCode, body: body);
  }

  /// Sends one generic batch request built by a provider adapter.
  ///
  /// Unlike [transcribeWav]/[transcribeInferenceWav], non-2xx responses are
  /// returned as [AsrHttpResult] so the adapter's `parseBatchResponse` can map
  /// provider error codes. Transport-level failures (timeouts, network,
  /// cancellation) still throw [AsrTransportException] /
  /// [AsrRequestCancelledException]. Timeout, cancellation and response-size
  /// semantics are shared with the legacy batch path.
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    final method = request.method;
    final uri = request.uri;
    final headers = request.headers;
    final contentType = request.contentType;
    final bodyBytes = request.bodyBytes;
    final streamingBody = request.streamingBody;
    _throwIfAborted(abort);
    final stopwatch = Stopwatch()..start();
    HttpClientRequest? httpRequest;
    AsrStreamingBodyAttempt? streamingAttempt;
    try {
      if (streamingBody != null) {
        streamingAttempt = await _openStreamingAttempt(
          streamingBody,
          stopwatch,
          timeout,
          abort,
        );
      }
      httpRequest = await _open(
        method,
        uri,
        timeout: _remaining(stopwatch, timeout),
        contentType: contentType,
        abort: abort,
      );
      try {
        for (final entry in headers.entries) {
          final name = entry.key;
          final lower = name.toLowerCase();
          if (lower == 'content-type' ||
              lower == 'content-length' ||
              lower == 'transfer-encoding' ||
              lower == 'accept-encoding') {
            continue;
          }
          httpRequest.headers.set(name, entry.value);
        }
      } on FormatException {
        httpRequest.abort();
        throw AsrTransportException(
          AsrTransportFailure.network,
          AppL10n.current.asrSecretInvalidKeyFormat,
          permanent: true,
        );
      }
      httpRequest.contentLength = request.contentLength;
      _throwIfAborted(abort);
      if (streamingBody != null) {
        await _pumpStreamingBody(
          httpRequest,
          streamingBody,
          streamingAttempt!,
          stopwatch,
          timeout,
          abort,
        );
      } else {
        if (bodyBytes.isNotEmpty) httpRequest.add(bodyBytes);
        await _flushRequest(
          httpRequest,
          _remaining(stopwatch, timeout),
          abort: abort,
        );
      }
      final response = await _closeRequest(
        httpRequest,
        _remaining(stopwatch, timeout),
        abort: abort,
      );
      httpRequest = null;
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name.toLowerCase()] = values.join(', ');
      });
      final responseBody = await _readBody(
        response,
        stopwatch,
        timeout,
        inactivityTimeout: inactivityTimeout ?? defaultInactivityTimeout,
        abort: abort,
      );
      return AsrHttpResult(
        statusCode: response.statusCode,
        body: responseBody,
        headers: responseHeaders,
      );
    } catch (error) {
      try {
        httpRequest?.abort();
      } catch (_) {}
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
      rethrow;
    } finally {
      final activeAttempt = streamingAttempt;
      streamingAttempt = null;
      if (activeAttempt != null) {
        try {
          await activeAttempt.close();
        } catch (_) {}
      }
    }
  }

  Object _classifyStreamingSourceError(Object error) {
    if (error is AsrTransportException ||
        error is AsrRequestCancelledException) {
      return error;
    }
    if (error is LocalTranscriptionFailure) {
      return AsrTransportException(
        AsrTransportFailure.network,
        error.message,
        permanent: true,
      );
    }
    if (error is TimeoutException) {
      return AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutRequest,
      );
    }
    // A streaming source is a local file reader. Never echo raw exception
    // text, which can include the formatted path or URL. A
    // FileSystemException's message field is path-free by definition; any
    // other unexpected error maps to a fixed localized message.
    final l = AppL10n.current;
    final detail = error is FileSystemException && error.message.isNotEmpty
        ? error.message
        : l.settingsAsrErrorUnknown;
    return AsrTransportException(
      AsrTransportFailure.network,
      l.asrErrorBatchRequestFailed(detail),
      permanent: true,
    );
  }

  Future<AsrStreamingBodyAttempt> _openStreamingAttempt(
    AsrStreamingBody body,
    Stopwatch stopwatch,
    Duration timeout,
    AsrRequestAbort? abort,
  ) {
    final remaining = _remaining(stopwatch, timeout);
    if (remaining <= Duration.zero) {
      throw AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutRequest,
      );
    }
    return _raceStage<AsrStreamingBodyAttempt>(
      start: body.open,
      timeout: remaining,
      timeoutMessage: _timeoutRequest,
      abort: abort,
      discardLateValue: (late) {
        unawaited(late.close().catchError((Object _) {}));
      },
      classifyError: _classifyStreamingSourceError,
    );
  }

  Future<void> _pumpStreamingBody(
    HttpClientRequest httpRequest,
    AsrStreamingBody body,
    AsrStreamingBodyAttempt attempt,
    Stopwatch stopwatch,
    Duration timeout,
    AsrRequestAbort? abort,
  ) async {
    final expected = body.contentLength;
    var written = 0;

    Future<List<int>?> pull() async {
      _throwIfAborted(abort);
      final remaining = _remaining(stopwatch, timeout);
      if (remaining <= Duration.zero) {
        throw AsrTransportException(
          AsrTransportFailure.timeout,
          _timeoutRequest,
        );
      }
      var chunk = await _raceStage<List<int>?>(
        start: attempt.next,
        timeout: remaining,
        timeoutMessage: _timeoutRequest,
        abort: abort,
        discardLateValue: (_) {},
        classifyError: _classifyStreamingSourceError,
      );
      while (chunk != null && chunk.isEmpty) {
        _throwIfAborted(abort);
        final nextRemaining = _remaining(stopwatch, timeout);
        if (nextRemaining <= Duration.zero) {
          throw AsrTransportException(
            AsrTransportFailure.timeout,
            _timeoutRequest,
          );
        }
        chunk = await _raceStage<List<int>?>(
          start: attempt.next,
          timeout: nextRemaining,
          timeoutMessage: _timeoutRequest,
          abort: abort,
          discardLateValue: (_) {},
          classifyError: _classifyStreamingSourceError,
        );
      }
      return chunk;
    }

    Future<void> writeChunk(List<int> chunk) async {
      _throwIfAborted(abort);
      if (written + chunk.length > expected) {
        throw AsrTransportException(
          AsrTransportFailure.network,
          AppL10n.current.asrErrorBatchRequestFailed('body length mismatch'),
          permanent: true,
        );
      }
      httpRequest.add(chunk);
      written += chunk.length;
      await _flushRequest(
        httpRequest,
        _remaining(stopwatch, timeout),
        abort: abort,
      );
    }

    // Pull the next chunk before flushing the current one so a source that
    // fails before producing real data never puts request headers on the
    // wire; each flushed chunk still applies socket backpressure.
    var pending = await pull();
    while (pending != null) {
      final current = pending;
      final next = await pull();
      await writeChunk(current);
      pending = next;
    }
    if (written != expected) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorBatchRequestFailed('body length mismatch'),
        permanent: true,
      );
    }
    _throwIfAborted(abort);
  }

  /// Sends [request] with [AsrRetryPolicy] retries for transient transport
  /// failures and retryable HTTP statuses (408/429/5xx).
  ///
  /// 429/503 `Retry-After` is parsed from the response headers and the delay is
  /// `max(policy backoff, Retry-After)`; a value larger than
  /// [AsrRetryPolicy.maxRetryAfter] fails fast without another attempt. Once
  /// attempts are exhausted, the last HTTP response is returned unchanged so
  /// the adapter's parser can map the provider-specific error body.
  Future<AsrHttpResult> sendWithRetry(
    AsrBatchRequest request, {
    AsrRetryPolicy policy = const AsrRetryPolicy(),
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
    bool Function()? shouldStop,
    void Function(AsrTransportException error, int nextAttempt, Duration delay)?
    onRetry,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    bool stopped() =>
        (abort?.isAborted ?? false) || (shouldStop?.call() ?? false);

    Future<void> wait(Duration delay) async {
      if (sleep != null) {
        await sleep(delay);
        return;
      }
      if (delay <= Duration.zero) return;
      final completer = Completer<void>();
      Timer? timer;
      void finish() {
        timer?.cancel();
        if (!completer.isCompleted) completer.complete();
      }

      timer = Timer(delay, finish);
      abort?.whenAborted.then((_) => finish());
      await completer.future;
    }

    Duration attemptDelay(int attemptNumber, Duration? serverDelay) {
      final exponential = policy.baseDelay * (1 << (attemptNumber - 1));
      final policyDelay = exponential > policy.maxDelay
          ? policy.maxDelay
          : exponential;
      if (serverDelay != null && serverDelay > policyDelay) {
        return serverDelay;
      }
      return policyDelay;
    }

    for (var attemptNumber = 1; ; attemptNumber++) {
      if (stopped()) throw const AsrRequestCancelledException();
      try {
        final result = await send(
          request,
          timeout: timeout,
          inactivityTimeout: inactivityTimeout,
          abort: abort,
        );
        if (stopped()) throw const AsrRequestCancelledException();
        final status = result.statusCode;
        final retryableStatus =
            status == 408 || status == 429 || status >= 500;
        if (!retryableStatus || attemptNumber >= policy.maxAttempts) {
          return result;
        }
        final serverDelay = AsrRetryPolicy.parseRetryAfter(
          result.headers['retry-after'],
        );
        if (serverDelay != null && serverDelay > policy.maxRetryAfter) {
          return result;
        }
        final delay = attemptDelay(attemptNumber, serverDelay);
        onRetry?.call(
          AsrTransportException(
            AsrTransportFailure.http,
            AppL10n.current.asrErrorBatchHttpStatus(status),
            statusCode: status,
            retryAfter: serverDelay,
          ),
          attemptNumber + 1,
          delay,
        );
        await wait(delay);
      } on AsrTransportException catch (error) {
        if (stopped()) throw const AsrRequestCancelledException();
        if (attemptNumber >= policy.maxAttempts || !error.isRetryable) {
          rethrow;
        }
        final serverDelay = error.retryAfter;
        if (serverDelay != null && serverDelay > policy.maxRetryAfter) {
          rethrow;
        }
        final delay = attemptDelay(attemptNumber, serverDelay);
        onRetry?.call(error, attemptNumber + 1, delay);
        await wait(delay);
      }
    }
  }

  /// POSTs one 16 kHz mono WAV chunk as multipart/form-data to the
  /// OpenAI-compatible `/v1/audio/transcriptions` endpoint.
  ///
  /// Returns the recognized text. A 401/403 is surfaced as
  /// [AsrTransportFailure.auth] so the caller never retries it. Every upload
  /// attempt shares one deadline across open, write, flush, close and body.
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    final fields = <String, String>{
      'response_format': 'json',
      if (model.trim().isNotEmpty) 'model': _sanitizeField(model),
      if (language.trim().isNotEmpty) 'language': _sanitizeField(language),
    };
    return _transcribeMultipart(
      uri,
      wavBytes: wavBytes,
      bearer: bearer,
      fields: fields,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    );
  }

  /// POSTs one 16 kHz mono WAV chunk to the native `/inference` endpoint.
  ///
  /// Multipart fields are fixed to `file` → `response_format=json` →
  /// `language` (omitted when empty); no `model` field is sent. The bearer
  /// header is omitted when no key is configured (anonymous servers), and the
  /// remaining timeout/cancellation/classification contract is shared with
  /// [transcribeWav].
  Future<String> transcribeInferenceWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    final fields = <String, String>{
      'response_format': 'json',
      if (language.trim().isNotEmpty) 'language': _sanitizeField(language),
    };
    return _transcribeMultipart(
      uri,
      wavBytes: wavBytes,
      bearer: bearer,
      fields: fields,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    );
  }

  /// Shared multipart WAV upload used by both wire protocols.
  Future<String> _transcribeMultipart(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required Map<String, String> fields,
    required Duration timeout,
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    _throwIfAborted(abort);
    final stopwatch = Stopwatch()..start();
    final boundary =
        '----anker-asr-${DateTime.now().microsecondsSinceEpoch}-'
        '${Random().nextInt(1 << 32).toRadixString(16)}';
    final contentLength = _multipartContentLength(
      boundary,
      wavBytes.length,
      fields,
    );
    HttpClientRequest? request;
    try {
      request = await _open(
        'POST',
        uri,
        bearer: bearer,
        timeout: _remaining(stopwatch, timeout),
        contentType: 'multipart/form-data; boundary=$boundary',
        abort: abort,
      );
      request.contentLength = contentLength;
      _throwIfAborted(abort);
      _writeMultipart(request, boundary, wavBytes, fields);
      await _flushRequest(request, _remaining(stopwatch, timeout), abort: abort);
      final response = await _closeRequest(
        request,
        _remaining(stopwatch, timeout),
        abort: abort,
      );
      request = null;
      final status = response.statusCode;
      if (status < 200 || status >= 300) {
        final retryAfter = _retryAfterOf(response.headers);
        await _discardResponse(response);
        final kind = status == 401 || status == 403
            ? AsrTransportFailure.auth
            : AsrTransportFailure.http;
        throw AsrTransportException(
          kind,
          AppL10n.current.asrErrorBatchHttpStatus(status),
          statusCode: status,
          retryAfter: retryAfter,
        );
      }
      final responseBody = await _readBody(
        response,
        stopwatch,
        timeout,
        inactivityTimeout: inactivityTimeout ?? defaultInactivityTimeout,
        abort: abort,
      );
      final result = AsrHttpResult(statusCode: status, body: responseBody);
      final decoded = result.json;
      if (decoded != null && decoded['text'] is String) {
        return (decoded['text'] as String).trim();
      }
      // Tolerate servers that answer with plain text despite response_format.
      return result.text.trim();
    } catch (error) {
      try {
        request?.abort();
      } catch (_) {}
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
      rethrow;
    }
  }

  Future<HttpClientRequest> _open(
    String method,
    Uri uri, {
    String? bearer,
    required Duration timeout,
    String? contentType,
    AsrRequestAbort? abort,
  }) async {
    if (_closed) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorHttpClientClosed,
        permanent: true,
      );
    }
    _throwIfAborted(abort);
    if (bearer != null &&
        bearer.isNotEmpty &&
        !isAsrKeyHeaderSafe(bearer)) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrSecretInvalidKeyFormat,
        permanent: true,
      );
    }
    if (timeout <= Duration.zero) {
      throw AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutOpen,
      );
    }
    final request = await _raceStage<HttpClientRequest>(
      start: () => _client.openUrl(method, uri),
      timeout: timeout,
      timeoutMessage: _timeoutOpen,
      abort: abort,
      discardLateValue: (late) {
        try {
          late.abort();
        } catch (_) {}
      },
      classifyError: _classifyOpenError,
    );
    if (abort?.isAborted ?? false) {
      try {
        request.abort();
      } catch (_) {}
      throw const AsrRequestCancelledException();
    }
    request.followRedirects = false;
    try {
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (bearer != null && bearer.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      if (contentType != null) {
        request.headers.set(HttpHeaders.contentTypeHeader, contentType);
      }
    } on FormatException {
      try {
        request.abort();
      } catch (_) {}
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrSecretInvalidKeyFormat,
        permanent: true,
      );
    }
    return request;
  }

  Future<void> _flushRequest(
    HttpClientRequest request,
    Duration timeout, {
    AsrRequestAbort? abort,
  }) async {
    if (abort?.isAborted ?? false) {
      try {
        request.abort();
      } catch (_) {}
      throw const AsrRequestCancelledException();
    }
    if (timeout <= Duration.zero) {
      try {
        request.abort();
      } catch (_) {}
      throw AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutRequest,
      );
    }
    try {
      await _raceStage<void>(
        start: () => request.flush(),
        timeout: timeout,
        timeoutMessage: _timeoutRequest,
        abort: abort,
        discardLateValue: (_) {},
        classifyError: _classifyWriteError,
      );
    } catch (_) {
      try {
        request.abort();
      } catch (_) {}
      rethrow;
    }
  }

  Future<HttpClientResponse> _closeRequest(
    HttpClientRequest request,
    Duration timeout, {
    AsrRequestAbort? abort,
  }) async {
    if (abort?.isAborted ?? false) {
      try {
        request.abort();
      } catch (_) {}
      throw const AsrRequestCancelledException();
    }
    if (timeout <= Duration.zero) {
      try {
        request.abort();
      } catch (_) {}
      throw AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutResponse,
      );
    }
    try {
      return await _raceStage<HttpClientResponse>(
        start: () => request.close(),
        timeout: timeout,
        timeoutMessage: _timeoutResponse,
        abort: abort,
        discardLateValue: (response) {
          unawaited(_discardResponse(response));
        },
        classifyError: _classifyCloseError,
      );
    } catch (_) {
      try {
        request.abort();
      } catch (_) {}
      rethrow;
    }
  }

  Future<Uint8List> _readBody(
    HttpClientResponse response,
    Stopwatch stopwatch,
    Duration totalTimeout, {
    required Duration inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    // Asynchronous completer: early failures complete the future before the
    // caller has attached its listener, so a synchronous completer would
    // report the error as an uncaught zone error in addition to the future.
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    var total = 0;
    var settled = false;
    Timer? deadline;
    StreamSubscription<List<int>>? subscription;

    void fail(Object error, [StackTrace? stack]) {
      if (settled) return;
      settled = true;
      deadline?.cancel();
      final active = subscription;
      subscription = null;
      unawaited(_discardResponse(response, subscription: active));
      if (!completer.isCompleted) completer.completeError(error, stack);
    }

    void onTimeout() {
      fail(
        AsrTransportException(AsrTransportFailure.timeout, _timeoutBody),
      );
    }

    if (abort?.isAborted ?? false) {
      fail(const AsrRequestCancelledException());
      return completer.future;
    }

    final initialRemaining = totalTimeout - stopwatch.elapsed;
    if (initialRemaining <= Duration.zero) {
      onTimeout();
      return completer.future;
    }
    deadline = Timer(initialRemaining, onTimeout);

    try {
      subscription = response.timeout(inactivityTimeout).listen(
        (chunk) {
          if (settled) return;
          total += chunk.length;
          if (total > maxResponseBytes) {
            fail(
              AsrTransportException(
                AsrTransportFailure.http,
                AppL10n.current.asrErrorResponseTooLarge,
              ),
            );
            return;
          }
          builder.add(chunk);
          if (stopwatch.elapsed >= totalTimeout) {
            onTimeout();
          }
        },
        onError: (Object error, StackTrace stack) {
          if (settled) return;
          fail(_classifyBodyError(error), stack);
        },
        onDone: () {
          if (settled) return;
          final declared = response.contentLength;
          if (declared >= 0 && total < declared) {
            fail(
              AsrTransportException(
                AsrTransportFailure.network,
                AppL10n.current.asrErrorResponseClosedEarly,
              ),
            );
            return;
          }
          settled = true;
          deadline?.cancel();
          subscription = null;
          if (!completer.isCompleted) {
            completer.complete(builder.takeBytes());
          }
        },
        cancelOnError: false,
      );
    } catch (error, stack) {
      fail(_classifyBodyError(error), stack);
      return completer.future;
    }

    if (abort != null) {
      abort.whenAborted.then((_) {
        if (!settled) fail(const AsrRequestCancelledException());
      });
    }
    return completer.future;
  }

  Future<T> _raceStage<T>({
    required Future<T> Function() start,
    required Duration timeout,
    required String timeoutMessage,
    required void Function(T lateValue) discardLateValue,
    required Object Function(Object error) classifyError,
    AsrRequestAbort? abort,
  }) {
    final completer = Completer<T>.sync();
    var settled = false;
    Timer? timer;
    void finishError(Object error, [StackTrace? stack]) {
      if (settled) return;
      settled = true;
      timer?.cancel();
      completer.completeError(error, stack);
    }
    void finishValue(T value) {
      if (settled) {
        try {
          discardLateValue(value);
        } catch (_) {}
        return;
      }
      settled = true;
      timer?.cancel();
      completer.complete(value);
    }
    timer = Timer(timeout, () {
      finishError(
        AsrTransportException(AsrTransportFailure.timeout, timeoutMessage),
      );
    });
    if (abort != null) {
      abort.whenAborted.then((_) {
        if (!settled) {
          finishError(const AsrRequestCancelledException());
        }
      });
    }
    Future<T>.sync(start).then(
      finishValue,
      onError: (Object error, StackTrace stack) {
        if (settled) return;
        finishError(classifyError(error), stack);
      },
    );
    return completer.future;
  }

  Future<void> _discardResponse(
    HttpClientResponse response, {
    StreamIterator<List<int>>? iterator,
    StreamSubscription<List<int>>? subscription,
  }) async {
    if (iterator != null) {
      try {
        await iterator.cancel();
        return;
      } catch (_) {}
    }
    if (subscription != null) {
      try {
        await subscription.cancel();
        return;
      } catch (_) {}
    }
    try {
      final sub = response.listen(
        null,
        onError: (Object _) {},
        cancelOnError: true,
      );
      await sub.cancel();
      return;
    } catch (_) {}
    try {
      final socket = await response.detachSocket();
      socket.destroy();
    } catch (_) {}
  }

  Duration _remaining(Stopwatch stopwatch, Duration timeout) =>
      timeout - stopwatch.elapsed;

  void _throwIfAborted(AsrRequestAbort? abort) {
    if (abort?.isAborted ?? false) {
      throw const AsrRequestCancelledException();
    }
  }

  Duration? _retryAfterOf(HttpHeaders headers) {
    final values = headers[HttpHeaders.retryAfterHeader];
    if (values == null || values.isEmpty) return null;
    return AsrRetryPolicy.parseRetryAfter(values.first);
  }

  Object _classifyOpenError(Object error) {
    if (error is AsrTransportException ||
        error is AsrRequestCancelledException) {
      return error;
    }
    final l = AppL10n.current;
    if (error is TimeoutException) {
      return AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutOpen,
      );
    }
    if (error is HandshakeException || error is TlsException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorConnectFailed('$error'),
        permanent: true,
      );
    }
    if (error is SocketException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorCannotConnect(error.message),
      );
    }
    if (error is HttpException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorHttpError(error.message),
      );
    }
    if (error is IOException) {
      // Every other dart:io failure must leave this layer classified, never
      // as a raw exception the UI could see.
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorConnectFailed('$error'),
      );
    }
    return error;
  }

  Object _classifyWriteError(Object error) {
    if (error is AsrTransportException ||
        error is AsrRequestCancelledException) {
      return error;
    }
    final l = AppL10n.current;
    if (error is TimeoutException) {
      return AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutRequest,
      );
    }
    if (error is HandshakeException || error is TlsException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorBatchRequestFailed('$error'),
        permanent: true,
      );
    }
    if (error is SocketException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorBatchRequestFailed(error.message),
      );
    }
    if (error is IOException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorBatchRequestFailed('$error'),
      );
    }
    return error;
  }

  Object _classifyCloseError(Object error) {
    if (error is AsrTransportException ||
        error is AsrRequestCancelledException) {
      return error;
    }
    final l = AppL10n.current;
    if (error is TimeoutException) {
      return AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutResponse,
      );
    }
    if (error is HandshakeException || error is TlsException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseFailed('$error'),
        permanent: true,
      );
    }
    if (error is SocketException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseInterrupted(error.message),
      );
    }
    if (error is HttpException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseFailed(error.message),
      );
    }
    if (error is IOException) {
      // The TLS handshake can fail here on HTTPS endpoints; keep it classified.
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseFailed('$error'),
      );
    }
    return error;
  }

  Object _classifyBodyError(Object error) {
    if (error is AsrTransportException ||
        error is AsrRequestCancelledException) {
      return error;
    }
    final l = AppL10n.current;
    if (error is TimeoutException) {
      return AsrTransportException(
        AsrTransportFailure.timeout,
        _timeoutBody,
      );
    }
    if (error is HandshakeException || error is TlsException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseReadFailed('$error'),
        permanent: true,
      );
    }
    if (error is SocketException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseReadFailed(error.message),
      );
    }
    if (error is HttpException) {
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseReadFailed(error.message),
      );
    }
    if (error is IOException) {
      // A broken or undecryptable TLS stream also surfaces as an IOException.
      return AsrTransportException(
        AsrTransportFailure.network,
        l.asrErrorResponseReadFailed('$error'),
      );
    }
    return AsrTransportException(
      AsrTransportFailure.network,
      l.asrErrorResponseReadFailed('$error'),
    );
  }

  static String _sanitizeField(String value) =>
      value.replaceAll(RegExp(r'[\r\n]'), ' ').trim();

  static int _multipartContentLength(
    String boundary,
    int wavLength,
    Map<String, String> fields,
  ) {
    var length = 0;
    void text(String value) => length += utf8.encode(value).length;
    text('--$boundary\r\n');
    text(
      'Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n',
    );
    text('Content-Type: audio/wav\r\n\r\n');
    length += wavLength;
    text('\r\n');
    for (final entry in fields.entries) {
      text('--$boundary\r\n');
      text('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
      text('${entry.value}\r\n');
    }
    text('--$boundary--\r\n');
    return length;
  }

  static void _writeMultipart(
    HttpClientRequest request,
    String boundary,
    List<int> wavBytes,
    Map<String, String> fields,
  ) {
    void text(String value) => request.add(utf8.encode(value));
    text('--$boundary\r\n');
    text(
      'Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n',
    );
    text('Content-Type: audio/wav\r\n\r\n');
    request.add(wavBytes);
    text('\r\n');
    for (final entry in fields.entries) {
      text('--$boundary\r\n');
      text('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
      text('${entry.value}\r\n');
    }
    text('--$boundary--\r\n');
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}

/// A hand-upgraded WebSocket.
///
/// `dart:io`'s `WebSocket.connect` hides the HTTP status of a failed upgrade,
/// but the design requires 401/403 to be classified and never retried. Doing
/// the RFC 6455 handshake manually lets us read the status before detaching the
/// socket and handing it to [WebSocket.fromUpgradedSocket].
class AsrWebSocketConnection {
  AsrWebSocketConnection._(this._socket, this._webSocket, this._client);

  final HttpClient _client;
  final Socket _socket;
  final WebSocket _webSocket;
  bool _closed = false;

  Stream<Object?> get messages => _webSocket;

  bool get isOpen => !_closed;

  static Future<AsrWebSocketConnection> connect(
    Uri uri, {
    String? bearer,
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
    bool redactQuery = false,
  }) async {
    if (bearer != null &&
        bearer.isNotEmpty &&
        !isAsrKeyHeaderSafe(bearer)) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrSecretInvalidKeyFormat,
        permanent: true,
        wsFailureKind: AsrWebSocketFailureKind.invalidKeyFormat,
      );
    }
    String sanitizeDetail(String detail) {
      var safe = redactAsrSecretText(
        detail,
        secret: bearer,
        secrets: headers?.values ?? const <String>[],
      );
      if (redactQuery) safe = redactAsrUrlQuery(safe);
      return safe;
    }

    final client = HttpClient()..connectionTimeout = timeout;
    HttpClientRequest? request;
    try {
      // `HttpClient` only speaks http/https; perform the RFC 6455 handshake as
      // a plain HTTP request on the equivalent scheme and then adopt the
      // upgraded socket.
      final handshakeUri = switch (uri.scheme) {
        'ws' => uri.replace(scheme: 'http'),
        'wss' => uri.replace(scheme: 'https'),
        _ => uri,
      };
      request = await client.openUrl('GET', handshakeUri).timeout(timeout);
      request.followRedirects = false;
      try {
        request.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
        request.headers.set(HttpHeaders.upgradeHeader, 'websocket');
        request.headers.set('Sec-WebSocket-Version', '13');
        request.headers.set('Sec-WebSocket-Key', _webSocketKey());
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (headers != null) {
          for (final entry in headers.entries) {
            final lower = entry.key.toLowerCase();
            if (lower == 'host' ||
                lower == 'connection' ||
                lower == 'upgrade' ||
                lower == 'sec-websocket-version' ||
                lower == 'sec-websocket-key' ||
                lower == 'accept-encoding') {
              continue;
            }
            request.headers.set(entry.key, entry.value);
          }
        }
        if (bearer != null &&
            bearer.isNotEmpty &&
            (headers == null ||
                !headers.keys.any(
                  (name) => name.toLowerCase() == 'authorization',
                ))) {
          request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
        }
      } on FormatException {
        request.abort();
        client.close(force: true);
        throw AsrTransportException(
          AsrTransportFailure.network,
          AppL10n.current.asrSecretInvalidKeyFormat,
          permanent: true,
          wsFailureKind: AsrWebSocketFailureKind.invalidKeyFormat,
        );
      }
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.switchingProtocols) {
        // Never read the response body: an untrusted server may echo the
        // Authorization header (API key) back. Only the status code is safe to
        // surface to health details, error events and the reconnect log.
        // Closing the client below discards any unread body.
        final code = response.statusCode;
        final kind = code == 401 || code == 403
            ? AsrTransportFailure.auth
            : AsrTransportFailure.http;
        throw AsrTransportException(
          kind,
          AppL10n.current.asrErrorWsHandshakeHttp(code),
          statusCode: code,
          wsFailureKind: AsrWebSocketFailureKind.httpStatus,
        );
      }
      final socket = await response.detachSocket().timeout(timeout);
      final webSocket = WebSocket.fromUpgradedSocket(
        socket,
        serverSide: false,
        compression: CompressionOptions.compressionOff,
      );
      return AsrWebSocketConnection._(socket, webSocket, client);
    } on TimeoutException {
      request?.abort();
      client.close(force: true);
      throw AsrTransportException(
        AsrTransportFailure.timeout,
        AppL10n.current.asrErrorWsHandshakeTimeout,
        wsFailureKind: AsrWebSocketFailureKind.timeout,
      );
    } on SocketException catch (error) {
      client.close(force: true);
      final detail = sanitizeDetail(error.message);
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorWsCannotConnect(detail),
        wsFailureKind: AsrWebSocketFailureKind.cannotConnect,
        wsFailureDetail: detail,
      );
    } on HttpException catch (error) {
      client.close(force: true);
      final detail = sanitizeDetail(error.message);
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorWsHandshakeFailed(detail),
        wsFailureKind: AsrWebSocketFailureKind.handshakeFailed,
        wsFailureDetail: detail,
      );
    } on IOException catch (error) {
      // Self-signed/untrusted wss certificates surface as HandshakeException
      // (a TlsException/IOException), not SocketException.
      client.close(force: true);
      final detail = sanitizeDetail('$error');
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorWsHandshakeFailed(detail),
        wsFailureKind: AsrWebSocketFailureKind.handshakeFailed,
        wsFailureDetail: detail,
      );
    } catch (error) {
      client.close(force: true);
      if (error is AsrTransportException) rethrow;
      final detail = sanitizeDetail('$error');
      throw AsrTransportException(
        AsrTransportFailure.network,
        AppL10n.current.asrErrorWsHandshakeFailed(detail),
        wsFailureKind: AsrWebSocketFailureKind.handshakeFailed,
        wsFailureDetail: detail,
      );
    }
  }

  static String _webSocketKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Encode(bytes);
  }

  void sendText(Map<String, Object?> message) {
    if (_closed) return;
    _webSocket.add(jsonEncode(message));
  }

  void sendBytes(List<int> bytes) {
    if (_closed || bytes.isEmpty) return;
    _webSocket.add(bytes);
  }

  Future<void> close([int code = 1000, String reason = '']) async {
    if (_closed) return;
    _closed = true;
    try {
      await _webSocket.close(code, reason).timeout(const Duration(seconds: 2));
    } catch (_) {
      // Peer already gone; the socket is torn down below.
    }
    try {
      await _socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {
      try {
        _socket.destroy();
      } catch (_) {}
    }
    _client.close(force: true);
  }
}

/// Injectable WebSocket reachability probe used by the preparation step.
typedef AsrStreamProbe = Future<void> Function(
  Uri uri, {
  String? bearer,
  required Duration timeout,
});

/// Handshake-only probe for `/v1/stream`: connect (expect 101), then close.
///
/// Never sends `{type:start}`, never touches PcmTap, never retries. [timeout]
/// caps each connect stage (`openUrl` / response / detach), so a successful
/// handshake cannot leak a timer. Close is bounded; the transport's own
/// `HttpClient` is force-closed even if the peer stalls.
///
/// A 101 response is the whole success criterion: the probe does not upload
/// audio or verify a transcription.
Future<void> probeAsrWebSocket(
  Uri uri, {
  String? bearer,
  required Duration timeout,
}) async {
  AsrWebSocketConnection connection;
  try {
    connection = await AsrWebSocketConnection.connect(
      uri,
      bearer: bearer,
      timeout: timeout,
    );
  } on AsrTransportException {
    rethrow;
  } catch (error) {
    // Keep the failure classified; never surface a raw exception to the UI.
    final detail = redactAsrSecretText('$error', secret: bearer);
    throw AsrTransportException(
      AsrTransportFailure.network,
      AppL10n.current.asrErrorWsHandshakeFailed(detail),
      wsFailureKind: AsrWebSocketFailureKind.handshakeFailed,
      wsFailureDetail: detail,
    );
  }
  try {
    // A 101 response is the whole success criterion; send nothing. Closing
    // releases the adopted socket and the internal HttpClient.
    await connection.close().timeout(const Duration(seconds: 3));
  } catch (_) {
    // Bounded best effort: connect() force-closes its HttpClient on failure,
    // and close() force-closes it after the socket attempts.
  }
}

/// Parsed server → client JSON message from `/v1/stream`.
@immutable
class AsrServerMessage {
  const AsrServerMessage({
    required this.type,
    this.token,
    this.text,
    this.code,
    this.gaps,
  });

  final String type;
  final int? token;
  final String? text;
  final String? code;
  final int? gaps;

  static AsrServerMessage? tryParse(Object? decoded) {
    if (decoded is! Map) return null;
    final type = decoded['type'];
    if (type is! String || type.isEmpty) return null;
    final token = decoded['token'];
    final text = decoded['text'];
    final code = decoded['code'];
    final gaps = decoded['gaps'];
    return AsrServerMessage(
      type: type,
      token: token is int ? token : null,
      text: text is String ? text : null,
      code: code is String ? code : null,
      gaps: gaps is int ? gaps : null,
    );
  }
}

/// 48 kHz → 16 kHz conversion for the batch path: causal windowed-sinc
/// low-pass followed by exactly 1-in-3 decimation.
///
/// Streaming mode forwards the untouched 48 kHz PCM. Batch mode has to build
/// 16 kHz WAV chunks because the upload endpoint expects a standard speech WAV.
/// State is retained across chunks so chunk boundaries do not restart the
/// filter.
class AsrDownsampler48to16 {
  AsrDownsampler48to16({this.taps = 31, double cutoffHz = 7000})
    : _coefficients = _buildCoefficients(taps, cutoffHz),
      _history = Float64List(taps);

  final int taps;
  final List<double> _coefficients;
  final Float64List _history;
  int _writeIndex = 0;
  int _samplesSeen = 0;
  int? _oddByte;

  Uint8List process(List<int> pcm48Bytes) {
    if (pcm48Bytes.isEmpty && _oddByte == null) return Uint8List(0);
    final input = BytesBuilder(copy: false);
    if (_oddByte != null) input.addByte(_oddByte!);
    input.add(pcm48Bytes);
    final bytes = input.takeBytes();
    final usable = bytes.length - (bytes.length % 2);
    _oddByte = usable == bytes.length ? null : bytes[usable];

    final output = BytesBuilder(copy: false);
    for (var i = 0; i < usable; i += 2) {
      var sample = bytes[i] | (bytes[i + 1] << 8);
      if (sample >= 0x8000) sample -= 0x10000;
      _history[_writeIndex] = sample.toDouble();
      _writeIndex = (_writeIndex + 1) % taps;
      _samplesSeen++;
      if (_samplesSeen % 3 != 0) continue;

      var accumulator = 0.0;
      for (var tap = 0; tap < taps; tap++) {
        var index = _writeIndex - 1 - tap;
        if (index < 0) index += taps;
        accumulator += _coefficients[tap] * _history[index];
      }
      final value = accumulator.round().clamp(-32768, 32767);
      output.addByte(value & 0xff);
      output.addByte((value >> 8) & 0xff);
    }
    return output.takeBytes();
  }

  void reset() {
    _history.fillRange(0, _history.length, 0);
    _writeIndex = 0;
    _samplesSeen = 0;
    _oddByte = null;
  }

  static List<double> _buildCoefficients(int taps, double cutoffHz) {
    const sampleRate = 48000.0;
    final fc = cutoffHz / sampleRate;
    final middle = (taps - 1) / 2.0;
    final coefficients = List<double>.filled(taps, 0);
    var sum = 0.0;
    for (var i = 0; i < taps; i++) {
      final n = i - middle;
      final sinc = n == 0 ? 2 * fc : sin(2 * pi * fc * n) / (pi * n);
      // Blackman window.
      final window =
          0.42 -
          0.5 * cos(2 * pi * i / (taps - 1)) +
          0.08 * cos(4 * pi * i / (taps - 1));
      coefficients[i] = sinc * window;
      sum += coefficients[i];
    }
    if (sum != 0) {
      for (var i = 0; i < taps; i++) {
        coefficients[i] /= sum;
      }
    }
    return List<double>.unmodifiable(coefficients);
  }
}

/// 44-byte RIFF/WAVE header for a PCM16 LE mono 16 kHz payload of
/// [wavDataBytes] bytes. Shared by [buildWav16k] and streamed WAV bodies.
Uint8List buildWav16kHeader(int wavDataBytes) {
  final dataLength = wavDataBytes;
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
  header.setUint16(20, 1, Endian.little); // PCM
  header.setUint16(22, 1, Endian.little); // mono
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  return header.buffer.asUint8List();
}

/// 44-byte RIFF/WAVE header + PCM16 LE mono 16 kHz payload.
Uint8List buildWav16k(List<int> pcm16kBytes) {
  final usable = pcm16kBytes.length - (pcm16kBytes.length % 2);
  final result = Uint8List(44 + usable);
  result.setRange(0, 44, buildWav16kHeader(usable));
  result.setRange(44, 44 + usable, pcm16kBytes);
  return result;
}

/// Joins ASR text segments without injecting spaces inside CJK runs.
///
/// Shared by the live batch path and the local-file transcription path so both
/// stitch chunk results with exactly the same rule.
String joinAsrText(String prefix, String next) {
  final left = prefix.trim();
  final right = next.trim();
  if (left.isEmpty) return right;
  if (right.isEmpty) return left;
  final last = left.codeUnitAt(left.length - 1);
  final first = right.codeUnitAt(0);
  final latinBoundary =
      ((last >= 0x30 && last <= 0x39) ||
          (last >= 0x41 && last <= 0x5a) ||
          (last >= 0x61 && last <= 0x7a)) &&
      ((first >= 0x30 && first <= 0x39) ||
          (first >= 0x41 && first <= 0x5a) ||
          (first >= 0x61 && first <= 0x7a));
  return latinBoundary ? '$left $right' : '$left$right';
}

/// Bounded exponential backoff for transient ASR transport failures.
@immutable
class AsrRetryPolicy {
  const AsrRetryPolicy({
    this.maxAttempts = 3,
    this.baseDelay = const Duration(milliseconds: 300),
    this.maxDelay = const Duration(seconds: 4),
    this.maxRetryAfter = const Duration(seconds: 10),
  });

  /// Total attempts per operation, including the first one.
  final int maxAttempts;
  final Duration baseDelay;
  final Duration maxDelay;

  /// A server `Retry-After` larger than this fails fast instead of waiting.
  final Duration maxRetryAfter;

  /// Parses a `Retry-After` header value (delay seconds or an HTTP date).
  static Duration? parseRetryAfter(String? raw, {DateTime Function()? now}) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    final seconds = int.tryParse(text);
    if (seconds != null) {
      if (seconds < 0) return null;
      return Duration(seconds: seconds);
    }
    try {
      final date = HttpDate.parse(text);
      final current = (now ?? DateTime.now)().toUtc();
      final difference = date.toUtc().difference(current);
      return difference.isNegative ? Duration.zero : difference;
    } catch (_) {
      return null;
    }
  }

  /// Runs [attempt], retrying retryable [AsrTransportException] failures with
  /// exponential backoff (or the server's `Retry-After` when present).
  Future<T> run<T>(
    Future<T> Function() attempt, {
    bool Function()? shouldStop,
    bool Function(AsrTransportException error)? isRetryable,
    void Function(AsrTransportException error, int nextAttempt, Duration delay)?
    onRetry,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final retryable =
        isRetryable ?? (AsrTransportException error) => error.isRetryable;
    final wait = sleep ?? (Duration delay) => Future<void>.delayed(delay);
    for (var attemptNumber = 1; ; attemptNumber++) {
      if (shouldStop?.call() ?? false) {
        throw const AsrRequestCancelledException();
      }
      try {
        return await attempt();
      } on AsrTransportException catch (error) {
        if (shouldStop?.call() ?? false) {
          throw const AsrRequestCancelledException();
        }
        if (attemptNumber >= maxAttempts || !retryable(error)) {
          rethrow;
        }
        final serverDelay = error.retryAfter;
        if (serverDelay != null && serverDelay > maxRetryAfter) {
          rethrow;
        }
        final exponential = baseDelay * (1 << (attemptNumber - 1));
        final policyDelay = exponential > maxDelay ? maxDelay : exponential;
        // Honor Retry-After but never wait less than the policy backoff.
        final Duration delay;
        if (serverDelay != null) {
          delay = serverDelay > policyDelay ? serverDelay : policyDelay;
        } else {
          delay = policyDelay;
        }
        final nextAttempt = attemptNumber + 1;
        onRetry?.call(error, nextAttempt, delay);
        await wait(delay);
      }
    }
  }
}
