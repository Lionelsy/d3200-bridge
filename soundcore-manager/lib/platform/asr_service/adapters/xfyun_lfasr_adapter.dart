import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../asr_config.dart';
import '../../asr_pcm_source.dart';
import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_secret_bundle.dart';
import '../../asr_transport.dart';
import 'xfyun_iat_adapter.dart';

export 'xfyun_errors.dart'
    show mapXfyunErrorCode, mapXfyunLfasrCode;
export 'xfyun_signing.dart' show xfyunLfasrSigna, xfyunMd5Hex;

/// iFlytek Long Form ASR (LFASR v2) adapter: upload binary audio, poll
/// getResult up to 100 times, parse the returned lattice/json_1best text.
///
/// `options.fileMode` controls long-audio routing:
/// * `auto` (default): ≤55 s uses the IAT single streaming session; >55 s uses
///   LFASR.
/// * `iat`: always IAT streaming.
/// * `lfasr`: always LFASR.
/// When auto falls back after LFASR reports not-enabled/quota (10105/11200),
/// segmented IAT is used and [AsrXfyunFileResult.usedIatFallback] is set.
class AsrXfyunLfasrAdapter implements AsrProviderAdapter {
  const AsrXfyunLfasrAdapter({
    this.now,
    this.defaultPollInterval = const Duration(seconds: 2),
    this.maxPolls = 100,
    this.maxIatSegmentSeconds = 55,
  });

  static const String defaultBaseUrl = 'https://raasr.xfyun.cn';
  static const String uploadPath = '/v2/api/upload';
  static const String resultPath = '/v2/api/getResult';
  static const String fallbackIatNoticeKey = 'settingsAsrFallbackIatNotice';
  static const String fileModeAuto = 'auto';
  static const String fileModeIat = 'iat';
  static const String fileModeLfasr = 'lfasr';

  final DateTime Function()? now;
  final Duration defaultPollInterval;
  final int maxPolls;
  final int maxIatSegmentSeconds;

  @override
  String get id => AsrProviderIds.xfyunLfasr;

  @override
  AsrProviderCapabilities get capabilities => const AsrProviderCapabilities(
    supportsBatch: true,
    supportsStream: false,
    hasHealthProbe: false,
    fileViaStream: false,
  );

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{
      'default': AsrSecretMode(
        required: <String>{AsrSecretFields.appId, AsrSecretFields.apiSecret},
        optional: <String>{AsrSecretFields.apiKey},
      ),
    },
    defaultMode: 'default',
    optionFields: <String, List<String>>{
      'fileMode': <String>[fileModeAuto, fileModeIat, fileModeLfasr],
    },
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.none;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) => buildUploadRequest(profile, secret, wav16k: wav16k);

  AsrBatchRequest buildUploadRequest(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    String? fileName,
    int? durationMs,
  }) {
    final ts = _timestampSeconds();
    final signa = xfyunLfasrSigna(
      appId: secret.appId,
      apiSecret: secret.apiSecret,
      timestampSeconds: ts,
    );
    final resolvedDuration =
        durationMs ?? xfyunWavDurationMs(wav16k) ?? _estimateDurationMs(wav16k);
    final query = _encodeQuery(<String, String>{
      'appId': secret.appId,
      'signa': signa,
      'ts': '$ts',
      'fileSize': '${wav16k.length}',
      'fileName':
          fileName ??
          profile.optionString('fileName') ??
          'audio.wav',
      'duration': '$resolvedDuration',
      'audioMode': 'fileStream',
      'language': _normalizeLfasrLanguage(profile.language),
    });
    final uri = Uri.parse(
      '${_apiBase(profile)}$uploadPath?$query',
    );
    return AsrBatchRequest(
      method: 'POST',
      uri: uri,
      contentType: 'application/octet-stream',
      bodyBytes: wav16k,
    );
  }

  /// Builds the streaming LFASR upload request: the body emits the 44-byte
  /// RIFF header and PCM chunks produced by [body]; [wavLength] is the total
  /// WAV byte length (`44 + wavDataBytes`).
  AsrBatchRequest buildUploadStreamRequest(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required int wavLength,
    required int durationMs,
    String? fileName,
    required AsrStreamingBody body,
  }) {
    final ts = _timestampSeconds();
    final signa = xfyunLfasrSigna(
      appId: secret.appId,
      apiSecret: secret.apiSecret,
      timestampSeconds: ts,
    );
    final query = _encodeQuery(<String, String>{
      'appId': secret.appId,
      'signa': signa,
      'ts': '$ts',
      'fileSize': '$wavLength',
      'fileName':
          fileName ??
          profile.optionString('fileName') ??
          'audio.wav',
      'duration': '$durationMs',
      'audioMode': 'fileStream',
      'language': _normalizeLfasrLanguage(profile.language),
    });
    final uri = Uri.parse(
      '${_apiBase(profile)}$uploadPath?$query',
    );
    return AsrBatchRequest(
      method: 'POST',
      uri: uri,
      contentType: 'application/octet-stream',
      bodyBytes: Uint8List(0),
      streamingBody: body,
    );
  }

  /// Whether this profile routes [durationMs] of audio through the IAT path:
  /// `fileMode=iat`, or `fileMode=auto` with an API key and audio that fits
  /// one IAT segment.
  bool routesToIat(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required int durationMs,
  }) {
    final mode = _fileMode(profile);
    final hasKey = secret.apiKey.trim().isNotEmpty;
    return mode == fileModeIat ||
        (mode == fileModeAuto &&
            hasKey &&
            durationMs <= maxIatSegmentSeconds * 1000);
  }

  /// The IAT profile derived from an LFASR profile (same API key/secret).
  AsrProfile iatProfileFor(AsrProfile profile) => _iatProfile(profile);

  AsrBatchRequest buildGetResultRequest(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required String orderId,
  }) {
    final ts = _timestampSeconds();
    final signa = xfyunLfasrSigna(
      appId: secret.appId,
      apiSecret: secret.apiSecret,
      timestampSeconds: ts,
    );
    final query = _encodeQuery(<String, String>{
      'appId': secret.appId,
      'signa': signa,
      'ts': '$ts',
      'orderId': orderId,
    });
    final uri = Uri.parse(
      '${_apiBase(profile)}$resultPath?$query',
    );
    return AsrBatchRequest(
      method: 'POST',
      uri: uri,
      bodyBytes: Uint8List(0),
    );
  }

  /// Parses an upload response and returns the `orderId`.
  String parseUploadResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status < 200 || status >= 300) {
      throw AsrProviderException(_mapHttpStatus(status));
    }
    final decoded = _decodeJson(body);
    if (decoded is! Map) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.server,
          userMessageKey: AsrErrorKeys.server,
          retryable: true,
        ),
      );
    }
    _throwIfErrorCode(decoded, status);
    final data = decoded['data'] ?? decoded['content'];
    final orderId = _extractOrderId(data) ?? _extractOrderId(decoded);
    if (orderId == null || orderId.isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.server,
          userMessageKey: AsrErrorKeys.server,
          retryable: true,
        ),
      );
    }
    return orderId;
  }

  XfyunLfasrResult parseResultResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status < 200 || status >= 300) {
      throw AsrProviderException(_mapHttpStatus(status));
    }
    final decoded = _decodeJson(body);
    if (decoded is! Map) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.server,
          userMessageKey: AsrErrorKeys.server,
          retryable: true,
        ),
      );
    }
    _throwIfErrorCode(decoded, status);
    final data = decoded['data'] ?? decoded['content'] ?? decoded;
    final dataMap = data is Map ? data : null;
    final orderInfo = dataMap?['orderInfo'] ??
        dataMap?['order_info'] ??
        decoded['orderInfo'] ??
        decoded['order_info'];
    final orderInfoMap = orderInfo is Map ? orderInfo : null;
    final rawStatus =
        orderInfoMap?['status'] ?? dataMap?['status'] ?? decoded['status'];
    final parsedStatus = rawStatus == null ? null : _parseInt(rawStatus);
    final statusCode = parsedStatus ?? -3;
    final orderResult = _findOrderResult(dataMap, decoded);
    final text = _parseLfasrText(orderResult);
    const knownPending = <int>{0, 1, 2, 3};
    const knownCompleted = <int>{4, 9};
    final known = parsedStatus != null &&
        (knownPending.contains(parsedStatus) ||
            knownCompleted.contains(parsedStatus) ||
            parsedStatus == -1 ||
            parsedStatus == -2);
    // Unknown or missing status is fail-closed: treating it as "still
    // processing" would poll 100 times for a malformed response.
    final failed = parsedStatus == null ||
        parsedStatus == -1 ||
        parsedStatus == -2 ||
        !known;
    final completed = !failed &&
        (parsedStatus == 4 ||
            parsedStatus == 9 ||
            (parsedStatus == 0 &&
                orderResult != null &&
                text.isNotEmpty));
    return XfyunLfasrResult(
      status: statusCode,
      text: text,
      isCompleted: completed,
      isFailed: failed,
    );
  }

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    final decoded = _decodeJson(body);
    if (decoded is Map &&
        (decoded.containsKey('orderInfo') ||
            decoded.containsKey('order_info') ||
            decoded.containsKey('orderResult') ||
            decoded.containsKey('order_result'))) {
      final result = parseResultResponse(status, headers, body);
      return result.isCompleted ? result.text : '';
    }
    final data = decoded is Map ? (decoded['data'] ?? decoded['content']) : null;
    if (decoded is Map &&
        (_extractOrderId(data) != null || _extractOrderId(decoded) != null)) {
      return parseUploadResponse(status, headers, body);
    }
    final result = parseResultResponse(status, headers, body);
    return result.text;
  }

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) {
    throw const AsrProviderException(
      AsrProviderError(
        kind: AsrProviderErrorKind.invalidRequest,
        userMessageKey: AsrErrorKeys.invalidRequest,
      ),
    );
  }

  /// Transcribes one 16 kHz WAV for the detail page.
  ///
  /// Chooses the path from `options.fileMode` and audio duration. Uses the
  /// closed-loop upload + poll flow for LFASR and falls back to segmented IAT
  /// when LFASR reports 10105/11200 in `auto` mode.
  Future<AsrXfyunFileResult> transcribeFile(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List wav16k, {
    AsrHttpClient? client,
    Duration? pollInterval,
    int? maxPollCount,
    void Function(String noticeKey)? onNotice,
    AsrRequestAbort? abort,
    Duration? totalTimeout,
    AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
  }) async {
    void throwIfAborted() {
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
    }

    throwIfAborted();
    final mode = _fileMode(profile);
    final durationMs = xfyunWavDurationMs(wav16k) ?? _estimateDurationMs(wav16k);
    final hasKey = secret.apiKey.trim().isNotEmpty;
    // `fileMode=auto` without an IAT apiKey must route straight to LFASR:
    // sending the short file to IAT otherwise fails with providerNotConfigured.
    final useIat = routesToIat(profile, secret, durationMs: durationMs);
    if (useIat) {
      final text = await _transcribeWithIat(
        profile,
        secret,
        wav16k,
        abort: abort,
      );
      return AsrXfyunFileResult(text: text);
    }
    final http = client ?? AsrHttpClient();
    final ownsClient = client == null;
    final interval = pollInterval ?? defaultPollInterval;
    final limit = maxPollCount ?? maxPolls;
    final perRequest = Duration(milliseconds: profile.timeoutMs);
    final overallLimit =
        totalTimeout ??
        interval * limit +
            perRequest * 2 +
            const Duration(seconds: 5);
    final stopwatch = Stopwatch()..start();

    Duration remainingBudget() {
      final left = overallLimit - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw const AsrProviderException(
          AsrProviderError(
            kind: AsrProviderErrorKind.timeout,
            userMessageKey: AsrErrorKeys.timeout,
            retryable: true,
          ),
        );
      }
      return left;
    }

    Duration requestTimeout() {
      final left = remainingBudget();
      return left < perRequest ? left : perRequest;
    }

    Future<AsrXfyunFileResult> handleFallback(
      AsrProviderException error,
    ) async {
      if (mode == fileModeAuto && _isFallbackCode(error.error.providerCode)) {
        if (!hasKey) throw error;
        throwIfAborted();
        onNotice?.call(fallbackIatNoticeKey);
        final text = await _transcribeWithIatSegmented(
          profile,
          secret,
          wav16k,
          abort: abort,
        );
        return AsrXfyunFileResult(
          text: text,
          usedIatFallback: true,
          noticeKey: fallbackIatNoticeKey,
        );
      }
      throw error;
    }

    try {
      String orderId;
      try {
        final uploadRequest = buildUploadRequest(
          profile,
          secret,
          wav16k: wav16k,
          durationMs: durationMs,
        );
        final uploadResult = await http.sendWithRetry(
          uploadRequest,
          policy: retryPolicy,
          timeout: requestTimeout(),
          abort: abort,
        );
        orderId = parseUploadResponse(
          uploadResult.statusCode,
          uploadResult.headers,
          uploadResult.text,
        );
      } on AsrProviderException catch (error) {
        return await handleFallback(error);
      }
      for (var attempt = 0; attempt < limit; attempt++) {
        throwIfAborted();
        try {
          final request = buildGetResultRequest(
            profile,
            secret,
            orderId: orderId,
          );
          final result = await http.sendWithRetry(
            request,
            policy: retryPolicy,
            timeout: requestTimeout(),
            abort: abort,
          );
          final parsed = parseResultResponse(
            result.statusCode,
            result.headers,
            result.text,
          );
          if (parsed.isCompleted) {
            return AsrXfyunFileResult(text: parsed.text);
          }
          if (parsed.isFailed) {
            throw const AsrProviderException(
              AsrProviderError(
                kind: AsrProviderErrorKind.server,
                userMessageKey: AsrErrorKeys.server,
              ),
            );
          }
        } on AsrProviderException catch (error) {
          return await handleFallback(error);
        }
        if (attempt + 1 < limit) {
          final left = remainingBudget();
          final delay = interval < left ? interval : left;
          await _sleepUnlessAborted(delay, abort);
        }
      }
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.timeout,
          userMessageKey: AsrErrorKeys.timeout,
          retryable: true,
        ),
      );
    } finally {
      if (ownsClient) http.close();
    }
  }

  /// Bounded variant of [transcribeFile] over a streamed [LocalPcm16File].
  ///
  /// The WAV payload is streamed from the source for each upload attempt
  /// (44-byte RIFF header + PCM chunks, exact Content-Length); routing,
  /// polling, timeouts, cancellation and the 10105/11200 IAT fallback mirror
  /// [transcribeFile].
  Future<AsrXfyunFileResult> transcribeFileStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    LocalPcm16File file, {
    AsrHttpClient? client,
    Duration? pollInterval,
    int? maxPollCount,
    void Function(String noticeKey)? onNotice,
    AsrRequestAbort? abort,
    Duration? totalTimeout,
    AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
  }) async {
    void throwIfAborted() {
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
    }

    throwIfAborted();
    final mode = _fileMode(profile);
    final wavDataBytes = await file.pcm16BytesWithCancellation(
      () => abort?.isAborted ?? false,
    );
    final durationMs = wavDataBytes * 1000 ~/ 32000;
    final hasKey = secret.apiKey.trim().isNotEmpty;
    if (routesToIat(profile, secret, durationMs: durationMs)) {
      final text = await _transcribeStreamWithIatSegmented(
        profile,
        secret,
        file,
        abort: abort,
      );
      return AsrXfyunFileResult(text: text);
    }
    final http = client ?? AsrHttpClient();
    final ownsClient = client == null;
    final interval = pollInterval ?? defaultPollInterval;
    final limit = maxPollCount ?? maxPolls;
    final perRequest = Duration(milliseconds: profile.timeoutMs);
    final overallLimit =
        totalTimeout ??
        interval * limit +
            perRequest * 2 +
            const Duration(seconds: 5);
    final stopwatch = Stopwatch()..start();

    Duration remainingBudget() {
      final left = overallLimit - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw const AsrProviderException(
          AsrProviderError(
            kind: AsrProviderErrorKind.timeout,
            userMessageKey: AsrErrorKeys.timeout,
            retryable: true,
          ),
        );
      }
      return left;
    }

    Duration requestTimeout() {
      final left = remainingBudget();
      return left < perRequest ? left : perRequest;
    }

    Future<AsrXfyunFileResult> handleFallback(
      AsrProviderException error,
    ) async {
      if (mode == fileModeAuto && _isFallbackCode(error.error.providerCode)) {
        if (!hasKey) throw error;
        throwIfAborted();
        onNotice?.call(fallbackIatNoticeKey);
        final text = await _transcribeStreamWithIatSegmented(
          profile,
          secret,
          file,
          abort: abort,
          plainConcat: true,
        );
        return AsrXfyunFileResult(
          text: text,
          usedIatFallback: true,
          noticeKey: fallbackIatNoticeKey,
        );
      }
      throw error;
    }

    try {
      String orderId;
      try {
        final uploadRequest = buildUploadStreamRequest(
          profile,
          secret,
          wavLength: 44 + wavDataBytes,
          durationMs: durationMs,
          body: RiffWavStreamingBody(
            file: file,
            wavDataBytes: wavDataBytes,
          ),
        );
        final uploadResult = await http.sendWithRetry(
          uploadRequest,
          policy: retryPolicy,
          timeout: requestTimeout(),
          abort: abort,
        );
        orderId = parseUploadResponse(
          uploadResult.statusCode,
          uploadResult.headers,
          uploadResult.text,
        );
      } on AsrProviderException catch (error) {
        return await handleFallback(error);
      }
      for (var attempt = 0; attempt < limit; attempt++) {
        throwIfAborted();
        try {
          final request = buildGetResultRequest(
            profile,
            secret,
            orderId: orderId,
          );
          final result = await http.sendWithRetry(
            request,
            policy: retryPolicy,
            timeout: requestTimeout(),
            abort: abort,
          );
          final parsed = parseResultResponse(
            result.statusCode,
            result.headers,
            result.text,
          );
          if (parsed.isCompleted) {
            return AsrXfyunFileResult(text: parsed.text);
          }
          if (parsed.isFailed) {
            throw const AsrProviderException(
              AsrProviderError(
                kind: AsrProviderErrorKind.server,
                userMessageKey: AsrErrorKeys.server,
              ),
            );
          }
        } on AsrProviderException catch (error) {
          return await handleFallback(error);
        }
        if (attempt + 1 < limit) {
          final left = remainingBudget();
          final delay = interval < left ? interval : left;
          await _sleepUnlessAborted(delay, abort);
        }
      }
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.timeout,
          userMessageKey: AsrErrorKeys.timeout,
          retryable: true,
        ),
      );
    } finally {
      if (ownsClient) http.close();
    }
  }

  /// Streams [file] through the IAT segmenter, one session per segment.
  ///
  /// With [plainConcat] the per-session texts are concatenated unchanged,
  /// matching the whole-buffer 10105/11200 fallback in [transcribeFile].
  /// Otherwise consecutive sessions are joined with [joinAsrText], which is
  /// the routed IAT path (`fileMode=iat` or a short `auto` request).
  Future<String> _transcribeStreamWithIatSegmented(
    AsrProfile profile,
    AsrSecretBundle secret,
    LocalPcm16File file, {
    AsrRequestAbort? abort,
    bool plainConcat = false,
  }) async {
    if (secret.apiKey.isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    final iatProfile = _iatProfile(profile);
    final iat = AsrXfyunIatAdapter(now: now);
    final source = await file.open();
    try {
      final segmenter = Pcm16BoundedSegmenter(
        source,
        maxSeconds: maxIatSegmentSeconds,
        lookbackSeconds: 3,
        frameBytes: 1280,
        silenceThresholdRms: 350,
      );
      var text = '';
      final buffer = StringBuffer();
      while (true) {
        if (abort?.isAborted ?? false) {
          throw const AsrRequestCancelledException();
        }
        final segment = await segmenter.nextSegment();
        if (segment == null || segment.isEmpty) break;
        if (abort?.isAborted ?? false) {
          throw const AsrRequestCancelledException();
        }
        final part = await iat.transcribePcm16k(
          iatProfile,
          secret,
          segment,
          timeout: Duration(milliseconds: profile.timeoutMs),
          abort: abort,
        );
        if (plainConcat) {
          buffer.write(part);
        } else {
          text = joinAsrText(text, part);
        }
      }
      return plainConcat ? buffer.toString() : text;
    } finally {
      await source.close();
    }
  }

  Future<String> _transcribeWithIat(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List wav16k, {
    AsrRequestAbort? abort,
  }) async {
    if (secret.apiKey.isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    final iatProfile = _iatProfile(profile);
    final pcm = xfyunExtractWavPcm16k(wav16k);
    final iat = AsrXfyunIatAdapter(now: now);
    return iat.transcribePcm16k(
      iatProfile,
      secret,
      pcm,
      timeout: Duration(milliseconds: profile.timeoutMs),
      abort: abort,
    );
  }

  Future<String> _transcribeWithIatSegmented(
    AsrProfile profile,
    AsrSecretBundle secret,
    Uint8List wav16k, {
    AsrRequestAbort? abort,
  }) async {
    if (secret.apiKey.isEmpty) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    final iatProfile = _iatProfile(profile);
    final pcm = xfyunExtractWavPcm16k(wav16k);
    final segments = splitPcm16kForIat(
      pcm,
      maxSeconds: maxIatSegmentSeconds,
    );
    final iat = AsrXfyunIatAdapter(now: now);
    final buffer = StringBuffer();
    for (final segment in segments) {
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
      final text = await iat.transcribePcm16k(
        iatProfile,
        secret,
        segment,
        timeout: Duration(milliseconds: profile.timeoutMs),
        abort: abort,
      );
      buffer.write(text);
    }
    return buffer.toString();
  }

  AsrProfile _iatProfile(AsrProfile profile) {
    final iatBaseUrl = profile.optionString('iatBaseUrl') ?? '';
    return profile.copyWith(
      provider: AsrProviderIds.xfyunIat,
      baseUrl: iatBaseUrl,
      model: '',
      options: const <String, Object?>{},
    );
  }

  int _timestampSeconds() =>
      ((now ?? DateTime.now)().millisecondsSinceEpoch ~/ 1000);

  String _apiBase(AsrProfile profile) {
    final raw = profile.baseUrl.trim();
    if (raw.isEmpty) return defaultBaseUrl;
    final normalized = normalizedAsrBaseUrl(raw);
    if (normalized == null) {
      throw const AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          userMessageKey: AsrErrorKeys.invalidRequest,
        ),
      );
    }
    final uri = Uri.parse(normalized);
    final httpScheme = switch (uri.scheme) {
      'wss' => 'https',
      'ws' => 'http',
      _ => uri.scheme,
    };
    final base = uri
        .replace(scheme: httpScheme)
        .toString()
        .replaceFirst(RegExp(r'/+$'), '');
    return base;
  }

  void _throwIfErrorCode(Map<Object?, Object?> decoded, int httpStatus) {
    final code = decoded['code'];
    if (code == null) return;
    if (_isSuccessCode(code)) return;
    throw AsrProviderException(
      mapXfyunLfasrCode(code, httpStatus: httpStatus),
    );
  }

  bool _isFallbackCode(String? providerCode) {
    final code = int.tryParse(providerCode ?? '');
    return code == 10105 || code == 11200;
  }

  String _fileMode(AsrProfile profile) {
    final raw = (profile.optionString('fileMode') ?? fileModeAuto)
        .toLowerCase();
    if (raw == fileModeIat || raw == fileModeLfasr) return raw;
    return fileModeAuto;
  }
}

/// Result of the file-transcription helper.
class XfyunLfasrResult {
  const XfyunLfasrResult({
    required this.status,
    required this.text,
    required this.isCompleted,
    required this.isFailed,
  });

  final int status;
  final String text;
  final bool isCompleted;
  final bool isFailed;
}

class AsrXfyunFileResult {
  const AsrXfyunFileResult({
    required this.text,
    this.usedIatFallback = false,
    this.noticeKey,
  });

  final String text;
  final bool usedIatFallback;
  final String? noticeKey;
}

Future<void> _sleepUnlessAborted(
  Duration delay,
  AsrRequestAbort? abort,
) async {
  if (abort?.isAborted ?? false) {
    throw const AsrRequestCancelledException();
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
  if (abort?.isAborted ?? false) {
    throw const AsrRequestCancelledException();
  }
}

bool _isSuccessCode(Object? raw) {
  if (raw == 0) return true;
  if (raw is num) return raw.toInt() == 0;
  final text = raw?.toString().trim() ?? '';
  return text == '0' || text == '000000' || text == 'success';
}

String _encodeQuery(Map<String, String> params) => params.entries
    .map(
      (entry) =>
          '${Uri.encodeComponent(entry.key)}=${Uri.encodeComponent(entry.value)}',
    )
    .join('&');

String _normalizeLfasrLanguage(String raw) {
  final lower = raw.trim().toLowerCase();
  if (lower.isEmpty) return 'autodialect';
  if (lower == 'zh' || lower == 'zh-cn' || lower == 'zh_cn') return 'zh_cn';
  if (lower == 'en' || lower == 'en-us' || lower == 'en_us') return 'en_us';
  return lower;
}

Object? _decodeJson(String body) {
  try {
    return jsonDecode(body);
  } catch (_) {
    return null;
  }
}

int? _parseInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

String? _extractOrderId(Object? node) {
  if (node is String) {
    final trimmed = node.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  if (node is Map) {
    for (final key in const <String>[
      'orderId',
      'order_id',
      'taskId',
      'task_id',
      'id',
    ]) {
      final value = node[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
  }
  return null;
}

Object? _findOrderResult(Map<Object?, Object?>? dataMap, Map<Object?, Object?> decoded) {
  for (final source in <Map<Object?, Object?>?>[dataMap, decoded]) {
    if (source == null) continue;
    for (final key in const <String>[
      'orderResult',
      'order_result',
      'result',
      'text',
    ]) {
      if (source.containsKey(key) && source[key] != null) {
        return source[key];
      }
    }
  }
  return null;
}

String _parseLfasrText(Object? value) {
  if (value == null) return '';
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      final decoded = _decodeJson(trimmed);
      if (decoded != null) return _parseLfasrText(decoded);
    }
    return trimmed;
  }
  if (value is List) {
    final parts = <String>[];
    for (final item in value) {
      final text = _parseLfasrText(item).trim();
      if (text.isNotEmpty) parts.add(text);
    }
    return parts.join('\n');
  }
  if (value is Map) {
    final lattice = value['lattice'];
    if (lattice is List) {
      final parts = <String>[];
      for (final item in lattice) {
        if (item is Map) {
          final candidate = item['json_1best'] ??
              item['json1best'] ??
              item['result'] ??
              item['text'] ??
              item;
          final text = _parseLfasrText(candidate).trim();
          if (text.isNotEmpty) parts.add(text);
        } else {
          final text = _parseLfasrText(item).trim();
          if (text.isNotEmpty) parts.add(text);
        }
      }
      if (parts.isNotEmpty) return parts.join('\n');
    }
    for (final key in const <String>['json_1best', 'json1best', 'st']) {
      final nested = value[key];
      if (nested != null) {
        final text = _parseStructuredResult(nested);
        if (text.isNotEmpty) return text;
      }
    }
    final textValue = value['text'];
    if (textValue is String) return textValue.trim();
    for (final key in const <String>['result', 'orderResult', 'order_result']) {
      if (value[key] != null) {
        final text = _parseLfasrText(value[key]);
        if (text.isNotEmpty) return text;
      }
    }
  }
  return '';
}

String _parseStructuredResult(Object? value) {
  if (value == null) return '';
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      final decoded = _decodeJson(trimmed);
      if (decoded != null) return _parseStructuredResult(decoded);
    }
    return trimmed;
  }
  if (value is List) {
    final buffer = StringBuffer();
    for (final item in value) {
      buffer.write(_parseStructuredResult(item));
    }
    return buffer.toString();
  }
  if (value is Map) {
    final st = value['st'];
    if (st is Map) return _parseStructuredResult(st);
    final rt = value['rt'];
    if (rt is List) {
      final buffer = StringBuffer();
      for (final segment in rt) {
        if (segment is Map) {
          final ws = segment['ws'];
          if (ws is List) {
            for (final wordSegment in ws) {
              if (wordSegment is Map) {
                final cw = wordSegment['cw'];
                if (cw is List) {
                  for (final word in cw) {
                    if (word is Map && word['w'] is String) {
                      buffer.write(word['w'] as String);
                    }
                  }
                } else if (wordSegment['w'] is String) {
                  buffer.write(wordSegment['w'] as String);
                }
              } else if (wordSegment is String) {
                buffer.write(wordSegment);
              }
            }
          } else if (segment['w'] is String) {
            buffer.write(segment['w'] as String);
          }
        }
      }
      return buffer.toString();
    }
    final ws = value['ws'];
    if (ws is List) {
      final buffer = StringBuffer();
      for (final item in ws) {
        if (item is Map) {
          final cw = item['cw'];
          if (cw is List) {
            for (final word in cw) {
              if (word is Map && word['w'] is String) {
                buffer.write(word['w'] as String);
              }
            }
          } else if (item['w'] is String) {
            buffer.write(item['w'] as String);
          }
        }
      }
      return buffer.toString();
    }
    if (value['w'] is String) return value['w'] as String;
    if (value['text'] is String) return (value['text'] as String).trim();
    for (final key in const <String>['json_1best', 'json1best', 'result']) {
      if (value[key] != null) {
        final text = _parseStructuredResult(value[key]);
        if (text.isNotEmpty) return text;
      }
    }
  }
  return '';
}

AsrProviderError _mapHttpStatus(int status) {
  if (status == 401 || status == 403) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: status,
      providerCode: status.toString(),
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (status == 429) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      httpStatus: status,
      providerCode: status.toString(),
      userMessageKey: AsrErrorKeys.quota,
      retryable: true,
    );
  }
  if (status >= 500) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.server,
      httpStatus: status,
      providerCode: status.toString(),
      userMessageKey: AsrErrorKeys.server,
      retryable: true,
    );
  }
  return AsrProviderError(
    kind: AsrProviderErrorKind.invalidRequest,
    httpStatus: status,
    providerCode: status.toString(),
    userMessageKey: AsrErrorKeys.invalidRequest,
  );
}

/// Parses a 16 kHz mono PCM16 WAV and returns duration in milliseconds.
int? xfyunWavDurationMs(Uint8List wav) {
  if (wav.length < 44) return null;
  final view = ByteData.sublistView(wav);
  if (utf8.decode(wav.sublist(0, 4), allowMalformed: true) != 'RIFF' ||
      utf8.decode(wav.sublist(8, 12), allowMalformed: true) != 'WAVE') {
    return null;
  }
  int? byteRate;
  int? dataSize;
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final id = utf8.decode(wav.sublist(offset, offset + 4), allowMalformed: true);
    final size = view.getUint32(offset + 4, Endian.little);
    final bodyStart = offset + 8;
    if (id == 'fmt ' && bodyStart + 16 <= wav.length) {
      byteRate = view.getUint32(bodyStart + 8, Endian.little);
    } else if (id == 'data') {
      dataSize = min(size, wav.length - bodyStart);
    }
    offset = bodyStart + size + (size.isOdd ? 1 : 0);
  }
  if (byteRate == null || byteRate <= 0 || dataSize == null) return null;
  return dataSize * 1000 ~/ byteRate;
}

int _estimateDurationMs(Uint8List wav16k) {
  final bytes = max(0, wav16k.length - 44);
  return bytes * 1000 ~/ (16000 * 2);
}

/// Returns the raw PCM16 payload of a WAV file (after the `data` chunk
/// header), or the input unchanged when it is already raw PCM.
Uint8List xfyunExtractWavPcm16k(Uint8List wav) {
  if (wav.length < 44) return wav;
  final view = ByteData.sublistView(wav);
  if (utf8.decode(wav.sublist(0, 4), allowMalformed: true) != 'RIFF' ||
      utf8.decode(wav.sublist(8, 12), allowMalformed: true) != 'WAVE') {
    return wav;
  }
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final id = utf8.decode(wav.sublist(offset, offset + 4), allowMalformed: true);
    final size = view.getUint32(offset + 4, Endian.little);
    final bodyStart = offset + 8;
    if (id == 'data') {
      final end = min(bodyStart + size, wav.length);
      return Uint8List.sublistView(wav, bodyStart, end);
    }
    offset = bodyStart + size + (size.isOdd ? 1 : 0);
  }
  return wav;
}

/// Splits raw 16 kHz PCM16 into ≤[maxSeconds] segments, preferring silence.
List<Uint8List> splitPcm16kForIat(
  Uint8List pcm16k, {
  int maxSeconds = 55,
  int silenceThresholdRms = 350,
}) {
  final safeMaxSeconds = maxSeconds < 1 ? 1 : maxSeconds;
  final maxBytes = 16000 * 2 * safeMaxSeconds;
  if (pcm16k.length <= maxBytes) {
    return <Uint8List>[Uint8List.fromList(pcm16k)];
  }
  const frameBytes = 1280;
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
    final lookback = min(start + 3 * 16000 * 2, limit - frameBytes);
    for (var pos = start; pos + frameBytes <= limit; pos += frameBytes) {
      if (pos >= lookback &&
          isSilentPcm16Frame(
            Uint8List.sublistView(pcm16k, pos, pos + frameBytes),
            thresholdRms: silenceThresholdRms,
          )) {
        cut = pos + frameBytes;
      }
    }
    if (cut <= start) cut = limit;
    segments.add(Uint8List.sublistView(pcm16k, start, cut));
    start = cut;
  }
  return segments;
}

/// Streams one LFASR upload WAV: 44-byte RIFF header followed by 16 kHz PCM
/// chunks from a fresh [LocalPcm16File] source per open attempt.
class RiffWavStreamingBody implements AsrStreamingBody {
  RiffWavStreamingBody({
    required this.file,
    required this.wavDataBytes,
  }) : contentLength = 44 + wavDataBytes;

  final LocalPcm16File file;
  final int wavDataBytes;

  @override
  final int contentLength;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    final source = await file.open();
    return _RiffWavStreamingAttempt(
      source: source,
      header: Uint8List.fromList(buildWav16kHeader(wavDataBytes)),
      wavDataBytes: wavDataBytes,
    );
  }
}

class _RiffWavStreamingAttempt implements AsrStreamingBodyAttempt {
  _RiffWavStreamingAttempt({
    required this.source,
    required this.header,
    required this.wavDataBytes,
  }) : remaining = wavDataBytes;

  static const int maxChunkBytes = 65536;

  final LocalPcm16Source source;
  final Uint8List header;
  final int wavDataBytes;
  int remaining;
  bool _sentHeader = false;
  bool _closed = false;

  @override
  Future<List<int>?> next() async {
    if (_closed) return null;
    if (!_sentHeader) {
      _sentHeader = true;
      return header;
    }
    if (remaining <= 0) return null;
    final want = min(maxChunkBytes, remaining);
    final chunk = await source.read(maxBytes: want);
    if (chunk == null || chunk.isEmpty) return null;
    if (chunk.length > remaining) {
      final usable = Uint8List.sublistView(chunk, 0, remaining);
      remaining = 0;
      return usable;
    }
    remaining -= chunk.length;
    return chunk;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await source.close();
  }
}
