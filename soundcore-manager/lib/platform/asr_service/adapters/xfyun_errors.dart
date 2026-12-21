import '../../asr_provider_adapter.dart';

/// Maps an iFlytek error number (IAT / LFASR shared table) to a structured
/// provider error. User-visible text is selected by ARB key only; raw server
/// bodies never reach [AsrProviderError].
AsrProviderError mapXfyunIatCode(
  Object? rawCode, {
  int? httpStatus,
  String? messageKeyOverride,
}) {
  final code = _parseCode(rawCode);
  final providerCode = sanitizeAsrProviderCode(code?.toString() ?? rawCode);
  if (code == 10005) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (code == 10105) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.notEnabled,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.notEnabled,
    );
  }
  if (code == 10163 || code == 10165) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.invalidRequest,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.invalidRequest,
    );
  }
  if (code == 10200) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.timeout,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.idleTimeout,
      retryable: true,
    );
  }
  if (code == 10114) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.invalidRequest,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.audioTooLong,
    );
  }
  if (code == 11200 || code == 11201 || code == 11202) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      httpStatus: httpStatus,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.quota,
    );
  }
  return AsrProviderError(
    kind: AsrProviderErrorKind.unknown,
    httpStatus: httpStatus,
    providerCode: providerCode,
    userMessageKey: messageKeyOverride ?? AsrErrorKeys.unknown,
  );
}

/// Alias for callers that map IAT / generic WebAPI codes without naming the
/// product explicitly in the call site.
AsrProviderError mapXfyunErrorCode(
  Object? rawCode, {
  int? httpStatus,
}) => mapXfyunIatCode(rawCode, httpStatus: httpStatus);

/// Maps LFASR codes, including the extra signature/quota numbers seen in the
/// file-transcription API.
AsrProviderError mapXfyunLfasrCode(
  Object? rawCode, {
  int? httpStatus,
}) {
  final code = _parseCode(rawCode);
  if (code == 100009) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: httpStatus,
      providerCode: sanitizeAsrProviderCode(code?.toString() ?? rawCode),
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  return mapXfyunIatCode(rawCode, httpStatus: httpStatus);
}

/// Maps WebSocket handshake HTTP status codes: 401 is credential/signature
/// failure while 403 is the >5 minute clock-skew rejection.
AsrProviderError mapXfyunHandshakeStatus(
  int status, {
  String? providerCode,
}) {
  if (status == 403) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.clockSkew,
    );
  }
  if (status == 401) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.auth,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.auth,
    );
  }
  if (status == 429) {
    return AsrProviderError(
      kind: AsrProviderErrorKind.quota,
      httpStatus: status,
      providerCode: providerCode,
      userMessageKey: AsrErrorKeys.quota,
      retryable: true,
    );
  }
  if (status >= 500) {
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

int? _parseCode(Object? rawCode) {
  if (rawCode is int) return rawCode;
  if (rawCode is num) return rawCode.toInt();
  if (rawCode is String) return int.tryParse(rawCode.trim());
  return null;
}
