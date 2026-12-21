import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// iFlytek WebAPI / LFASR signing helpers.
///
/// Kept in a separate file so the HMAC primitives can be unit-tested against
/// fixed golden vectors without opening a socket.
String xfyunMd5Hex(String value) {
  final digest = MD5Digest().process(utf8.encode(value));
  final buffer = StringBuffer();
  for (final byte in digest) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

List<int> _hmac(List<int> keyBytes, List<int> message, HMac mac) {
  mac.init(KeyParameter(Uint8List.fromList(keyBytes)));
  return mac.process(Uint8List.fromList(message));
}

/// RFC 1123 UTC date used by the WebAPI handshake (`Wed, 10 Jul 2019 ...`).
String xfyunRfc1123Date(DateTime dateTime) =>
    HttpDate.format(dateTime.toUtc());

/// Canonical LFASR v2 signature:
/// `Base64(HMAC-SHA1(MD5hex(appId + ts), apiSecret))`.
///
/// Note the HMAC input is the *hex string* of the MD5 digest (not raw digest
/// bytes), matching the official signing example. The golden test vector lives
/// in the test suite rather than in library comments.
String xfyunLfasrSigna({
  required String appId,
  required String apiSecret,
  required int timestampSeconds,
}) {
  final digestHex = xfyunMd5Hex('$appId$timestampSeconds');
  final keyBytes = utf8.encode(apiSecret);
  final mac = HMac(SHA1Digest(), 64);
  final signature = _hmac(keyBytes, utf8.encode(digestHex), mac);
  return base64.encode(signature);
}

/// Canonical RTASR handshake signature:
/// `Base64(HMAC-SHA1(MD5hex(appid + ts), apiKey))`.
///
/// The HMAC input is the lowercase hex string of the MD5 digest, matching the
/// iFlytek WebAPI signing convention. The golden vector lives in tests.
String xfyunRtasrSigna({
  required String appId,
  required String apiKey,
  required int timestampSeconds,
}) {
  final digestHex = xfyunMd5Hex('$appId$timestampSeconds');
  final mac = HMac(SHA1Digest(), 64);
  final signature = _hmac(utf8.encode(apiKey), utf8.encode(digestHex), mac);
  return base64.encode(signature);
}

/// Signature parameter for the IAT handshake URL.
String xfyunIatSignature({
  required String host,
  required String path,
  required String date,
  required String apiSecret,
}) {
  final origin = 'host: $host\ndate: $date\nGET $path HTTP/1.1';
  final mac = HMac(SHA256Digest(), 64);
  final signature = _hmac(utf8.encode(apiSecret), utf8.encode(origin), mac);
  return base64.encode(signature);
}

/// `authorization` query value (base64 of the unencoded authorization block).
String xfyunIatAuthorization({
  required String host,
  required String path,
  required String date,
  required String apiKey,
  required String apiSecret,
}) {
  final signature = xfyunIatSignature(
    host: host,
    path: path,
    date: date,
    apiSecret: apiSecret,
  );
  final raw =
      'api_key="$apiKey", algorithm="hmac-sha256", '
      'headers="host date request-line", signature="$signature"';
  return base64.encode(utf8.encode(raw));
}

/// Builds a fresh signed IAT URL. Callers must invoke this for every handshake
/// (never cache the URL, because `date` is part of the signature and the
/// server rejects clock drift beyond 300 seconds).
Uri xfyunIatSignedUri({
  required Uri baseUri,
  required String apiKey,
  required String apiSecret,
  DateTime? now,
  String path = '/v2/iat',
}) {
  final actualPath = path.trim().isEmpty
      ? '/v2/iat'
      : (path.startsWith('/') ? path : '/$path');
  final hostHeader = _hostHeader(baseUri);
  final date = xfyunRfc1123Date(now ?? DateTime.now());
  final authorization = xfyunIatAuthorization(
    host: hostHeader,
    path: actualPath,
    date: date,
    apiKey: apiKey,
    apiSecret: apiSecret,
  );
  final query =
      'authorization=${Uri.encodeComponent(authorization)}'
      '&date=${Uri.encodeComponent(date)}'
      '&host=${Uri.encodeComponent(hostHeader)}';
  final scheme = baseUri.scheme == 'http' || baseUri.scheme == 'ws'
      ? 'ws'
      : 'wss';
  return Uri.parse('$scheme://${baseUri.authority}$actualPath?$query');
}

String _hostHeader(Uri uri) {
  final isDefaultPort =
      (uri.scheme == 'https' || uri.scheme == 'wss') && uri.port == 443 ||
      (uri.scheme == 'http' || uri.scheme == 'ws') && uri.port == 80;
  if (uri.hasPort && !isDefaultPort) return '${uri.host}:${uri.port}';
  return uri.host;
}
