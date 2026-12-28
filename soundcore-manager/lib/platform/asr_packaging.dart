import 'dart:isolate';
import 'dart:typed_data';

import 'asr_provider_adapter.dart';
import 'asr_transport.dart' show buildWav16k;

/// Largest 16 kHz PCM16 segment packaged synchronously on the main isolate
/// (512 KiB = 16 s); larger bounded segments are packaged in a worker isolate.
const int mainThreadPackagingBudgetBytes = 512 * 1024;

/// Builds the WAV + multipart payload for one bounded 16 kHz PCM16 segment.
///
/// [pcm16k] must already be a bounded segment (for example one chunk or one
/// provider segment). Segments within [budgetBytes] are packaged
/// synchronously; larger ones run in an [Isolate.run] worker. Only plain
/// sendable values cross the isolate boundary: the bounded PCM as
/// [TransferableTypedData], the sanitized field map, and the boundary string;
/// the result returns as [TransferableTypedData].
Future<AsrMultipartPayload> buildWavMultipartBounded(
  Uint8List pcm16k,
  Map<String, String> fields, {
  String? boundary,
  int budgetBytes = mainThreadPackagingBudgetBytes,
}) async {
  final actualBoundary = boundary ?? newAsrMultipartBoundary();
  final sanitizedFields = <String, String>{
    for (final entry in fields.entries)
      entry.key: sanitizeAsrMultipartField(entry.value),
  };
  if (pcm16k.length <= budgetBytes) {
    return buildAsrMultipart(
      wavBytes: buildWav16k(pcm16k),
      fields: sanitizedFields,
      boundary: actualBoundary,
    );
  }
  final transfer = TransferableTypedData.fromList(<Uint8List>[pcm16k]);
  final boundaryForWorker = actualBoundary;
  final fieldsForWorker = sanitizedFields;
  final result = await Isolate.run<TransferableTypedData>(() {
    final pcm = transfer.materialize().asUint8List();
    final payload = buildAsrMultipart(
      wavBytes: buildWav16k(pcm),
      fields: fieldsForWorker,
      boundary: boundaryForWorker,
    );
    return TransferableTypedData.fromList(<Uint8List>[payload.bodyBytes]);
  });
  final bodyBytes = result.materialize().asUint8List();
  return AsrMultipartPayload(
    boundary: actualBoundary,
    contentType: 'multipart/form-data; boundary=$actualBoundary',
    bodyBytes: Uint8List.fromList(bodyBytes),
  );
}
