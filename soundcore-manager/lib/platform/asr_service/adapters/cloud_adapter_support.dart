import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../asr_profile.dart';
import '../../asr_provider_adapter.dart';
import '../../asr_transport.dart';
import 'openai_adapter.dart' show mapOpenAiHttpError;

/// Maps a WebSocket transport failure into the provider error vocabulary.
AsrProviderError mapCloudWsTransportError(AsrTransportException error) {
  final status = error.statusCode;
  if (status != null) {
    return mapOpenAiHttpError(
      status: status,
      providerCode: status.toString(),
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

/// Maps an HTTP batch failure without copying raw response bodies.
AsrProviderError mapCloudHttpStatus(int status, {String? body}) =>
    mapOpenAiHttpError(status: status, body: body);

/// Resolves a WS endpoint from profile.baseUrl or a provider default.
///
/// The returned URI always keeps a path and merges existing query parameters
/// with [query]. Invalid user input returns null so adapters fail closed.
Uri? resolveCloudWsEndpoint(
  AsrProfile profile, {
  required String defaultBaseUrl,
  required String defaultPath,
  Map<String, String> query = const <String, String>{},
}) {
  final raw = profile.baseUrl.trim();
  late final Uri base;
  if (raw.isEmpty) {
    base = Uri.parse(defaultBaseUrl);
  } else {
    final parsed = Uri.tryParse(raw);
    if (parsed == null || parsed.host.isEmpty) return null;
    if (parsed.scheme != 'ws' &&
        parsed.scheme != 'wss' &&
        parsed.scheme != 'http' &&
        parsed.scheme != 'https') {
      return null;
    }
    base = parsed;
  }
  final scheme = switch (base.scheme) {
    'http' => 'ws',
    'https' => 'wss',
    _ => base.scheme,
  };
  var path = base.path;
  if (path.isEmpty || path == '/') {
    path = defaultPath.startsWith('/') ? defaultPath : '/$defaultPath';
  }
  final merged = <String, String>{
    ...base.queryParameters,
    ...query,
  };
  return base.replace(
    scheme: scheme,
    path: path,
    queryParameters: merged.isEmpty ? null : merged,
  );
}

/// Like [resolveCloudWsEndpoint] but requires the profile to carry a base
/// URL (workspace-specific WS endpoints).
Uri? resolveRequiredWsEndpoint(
  AsrProfile profile, {
  required String defaultPath,
  Map<String, String> query = const <String, String>{},
}) {
  final raw = profile.baseUrl.trim();
  if (raw.isEmpty) return null;
  final parsed = Uri.tryParse(raw);
  if (parsed == null || parsed.host.isEmpty) return null;
  if (parsed.scheme != 'ws' &&
      parsed.scheme != 'wss' &&
      parsed.scheme != 'http' &&
      parsed.scheme != 'https') {
    return null;
  }
  final scheme = switch (parsed.scheme) {
    'http' => 'ws',
    'https' => 'wss',
    _ => parsed.scheme,
  };
  var path = parsed.path;
  if (path.isEmpty || path == '/') {
    path = defaultPath.startsWith('/') ? defaultPath : '/$defaultPath';
  }
  final merged = <String, String>{...parsed.queryParameters, ...query};
  return parsed.replace(
    scheme: scheme,
    path: path,
    queryParameters: merged.isEmpty ? null : merged,
  );
}

/// Like [resolveCloudWsEndpoint] but for HTTP(S) endpoints with a base URL
/// that must be present (workspace-specific providers).
Uri? resolveRequiredHttpEndpoint(
  AsrProfile profile, {
  required String defaultBaseUrl,
  required String defaultPath,
  Map<String, String> query = const <String, String>{},
  bool appendDefaultPath = false,
}) {
  final raw = profile.baseUrl.trim();
  late final Uri base;
  if (raw.isEmpty) {
    if (defaultBaseUrl.isEmpty) return null;
    base = Uri.parse(defaultBaseUrl);
  } else {
    final parsed = Uri.tryParse(raw);
    if (parsed == null || parsed.host.isEmpty) return null;
    if (parsed.scheme != 'http' && parsed.scheme != 'https') return null;
    base = parsed;
  }
  var path = base.path;
  final normalizedDefaultPath =
      defaultPath.startsWith('/') ? defaultPath : '/$defaultPath';
  if (path.isEmpty ||
      path == '/' ||
      (appendDefaultPath &&
          path != normalizedDefaultPath &&
          !path.endsWith(normalizedDefaultPath))) {
    if (path.isEmpty || path == '/') {
      path = normalizedDefaultPath;
    } else {
      final prefix = path.endsWith('/')
          ? path.substring(0, path.length - 1)
          : path;
      path = '$prefix$normalizedDefaultPath';
    }
  }
  final merged = <String, String>{...base.queryParameters, ...query};
  return base.replace(
    path: path,
    queryParameters: merged.isEmpty ? null : merged,
  );
}

/// Builds a URL-safe random task identifier (UUID v4 shape) without adding
/// a dependency.
String newProviderTaskId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

/// Converts WAV bytes into a `data:audio/wav;base64,...` URI.
String wavDataUri(Uint8List wav) => 'data:audio/wav;base64,${base64Encode(wav)}';

/// Multipart field sanitizer shared by providers.
String cloudField(String value) => sanitizeAsrMultipartField(value);

/// Small helper for tests and adapters to sleep cancellably.
Future<void> abortableDelay(
  Duration delay,
  AsrRequestAbort? abort,
) async {
  if (abort == null || delay <= Duration.zero) {
    await Future<void>.delayed(delay);
    return;
  }
  final completer = Completer<void>();
  Timer? timer;
  var done = false;
  void finish() {
    if (done) return;
    done = true;
    timer?.cancel();
    if (!completer.isCompleted) completer.complete();
  }

  timer = Timer(delay, finish);
  abort.whenAborted.then((_) => finish());
  await completer.future;
}
