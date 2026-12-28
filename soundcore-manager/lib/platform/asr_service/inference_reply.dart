part of '../asr_service.dart';

/// Shared reply seam for batch-style local transcription requests.
///
/// Every offline and live parse site goes through this helper so the built-in
/// inference adapter keeps its structured reply (text, segments, truncation
/// and notice) while every other adapter stays text-only.
AsrInferenceReply _parseAsrReply(
  AsrProviderAdapter adapter,
  AsrHttpResult response,
) {
  if (adapter is AsrInferenceAdapter) {
    return adapter.parseBatchReply(
      response.statusCode,
      response.headers,
      response.text,
    );
  }
  return AsrInferenceReply(
    text: adapter.parseBatchResponse(
      response.statusCode,
      response.headers,
      response.text,
    ),
  );
}
