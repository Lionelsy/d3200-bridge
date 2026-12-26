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
    if (parsed == null || parsed.host.isEmpty || parsed.userInfo.isNotEmpty) {
      return null;
    }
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
  if (parsed == null || parsed.host.isEmpty || parsed.userInfo.isNotEmpty) {
    return null;
  }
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
    if (parsed == null || parsed.host.isEmpty || parsed.userInfo.isNotEmpty) {
      return null;
    }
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

/// Offset-based PCM queue: O(1) append and no repeated whole-buffer copies.
///
/// When [maxBytes] is set, appending past the bound drops the oldest bytes so
/// audio buffered during a slow handshake cannot grow memory without limit.
class CloudPcmQueue {
  CloudPcmQueue({this.maxBytes});

  final int? maxBytes;
  final List<Uint8List> _chunks = <Uint8List>[];
  int _head = 0;
  int _headOffset = 0;
  int _length = 0;

  int get length => _length;
  bool get isEmpty => _length == 0;
  bool get isNotEmpty => _length > 0;

  /// Appends [chunk] and returns the number of oldest bytes dropped by the
  /// [maxBytes] bound (0 when nothing was dropped).
  int add(Uint8List chunk) {
    if (chunk.isEmpty) return 0;
    _chunks.add(chunk);
    _length += chunk.length;
    final limit = maxBytes;
    if (limit == null || _length <= limit) return 0;
    return dropOldest(_length - limit);
  }

  /// Drops up to [count] oldest bytes and returns how many were removed.
  int dropOldest(int count) {
    if (count <= 0 || _length == 0) return 0;
    var remaining = count > _length ? _length : count;
    final dropped = remaining;
    while (remaining > 0) {
      final chunk = _chunks[_head];
      final available = chunk.length - _headOffset;
      final step = remaining < available ? remaining : available;
      _headOffset += step;
      _length -= step;
      remaining -= step;
      if (_headOffset >= chunk.length) {
        _headOffset = 0;
        _head++;
        if (_head > 32 && _head * 2 >= _chunks.length) {
          _chunks.removeRange(0, _head);
          _head = 0;
        } else if (_head >= _chunks.length) {
          _chunks.clear();
          _head = 0;
        }
      }
    }
    return dropped;
  }

  Uint8List take(int count) {
    if (count <= 0 || _length == 0) return Uint8List(0);
    final n = count > _length ? _length : count;
    final out = Uint8List(n);
    var written = 0;
    while (written < n) {
      final chunk = _chunks[_head];
      final available = chunk.length - _headOffset;
      final copyLength = n - written < available ? n - written : available;
      out.setRange(written, written + copyLength, chunk, _headOffset);
      written += copyLength;
      _headOffset += copyLength;
      _length -= copyLength;
      if (_headOffset >= chunk.length) {
        _headOffset = 0;
        _head++;
        if (_head > 32 && _head * 2 >= _chunks.length) {
          _chunks.removeRange(0, _head);
          _head = 0;
        } else if (_head >= _chunks.length) {
          _chunks.clear();
          _head = 0;
        }
      }
    }
    return out;
  }

  Uint8List takeRemaining() => take(_length);

  void clear() {
    _chunks.clear();
    _head = 0;
    _headOffset = 0;
    _length = 0;
  }
}
