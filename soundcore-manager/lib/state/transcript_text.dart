// Text helpers for transcripts that are already stored on disk.
//
// Text comes either from the live ASR path or from a user-initiated
// transcription of a saved local file; these functions only normalize and
// decorate that stored text for display.

import '../l10n/app_l10n.dart';

/// One diarized speaker found in a completed transcript.
class TranscriptSpeaker {
  const TranscriptSpeaker({
    required this.id,
    required this.defaultLabel,
    required this.displayLabel,
  });

  /// Diarization-assigned identifier, scoped to one recording.
  final String id;
  final String defaultLabel;
  final String displayLabel;
}

final RegExp _transcriptSpeakerPrefix = RegExp(
  r'^说话人\s+([^：\r\n]+)：',
  multiLine: true,
);

/// Localized default label for the diarized speaker [id].
String transcriptDefaultSpeakerLabel(String id, {AppLocalizations? l10n}) =>
    (l10n ?? AppL10n.current).transcriptDefaultSpeaker(id);

/// Whether [label] is the current-locale default label for speaker [id].
bool isTranscriptDefaultSpeakerLabel(
  String label,
  String id, {
  AppLocalizations? l10n,
}) => label == transcriptDefaultSpeakerLabel(id, l10n: l10n);

/// Extract diarized speakers in first-appearance order.
List<TranscriptSpeaker> extractTranscriptSpeakers(
  String transcript, {
  Map<String, String> aliases = const {},
}) {
  final seen = <String>{};
  final speakers = <TranscriptSpeaker>[];
  for (final match in _transcriptSpeakerPrefix.allMatches(transcript)) {
    final id = match.group(1)!.trim();
    if (id.isEmpty || !seen.add(id)) continue;
    final defaultLabel = transcriptDefaultSpeakerLabel(id);
    final alias = aliases[id]?.trim();
    speakers.add(
      TranscriptSpeaker(
        id: id,
        defaultLabel: defaultLabel,
        displayLabel: alias == null || alias.isEmpty ? defaultLabel : alias,
      ),
    );
  }
  return speakers;
}

/// Apply recording-specific aliases only to canonical line-start prefixes.
String applyTranscriptSpeakerAliases(
  String transcript,
  Map<String, String> aliases,
) {
  if (transcript.isEmpty || aliases.isEmpty) return transcript;
  return transcript.replaceAllMapped(_transcriptSpeakerPrefix, (match) {
    final id = match.group(1)!.trim();
    final alias = aliases[id]?.trim();
    return alias == null || alias.isEmpty ? match.group(0)! : '$alias：';
  });
}

/// Normalize legacy markers in stored transcript text.
///
/// Transcripts written by the removed transcription pipeline may contain a
/// bare `<end>` marker. Convert it to a paragraph break, then tidy whitespace
/// so the historical text stays readable.
String normalizeSttText(String raw) {
  var t = raw;
  // Legacy endpoint marker → paragraph break.
  t = t.replaceAll(RegExp(r'\s*<end>\s*', caseSensitive: false), '\n');
  // Collapse spaces/tabs within a line (keep newlines).
  t = t.replaceAll(RegExp(r'[^\S\n]+'), ' ');
  // Trim spaces at line edges; collapse 3+ blank lines to one blank line.
  t = t
      .split('\n')
      .map((line) => line.trim())
      .join('\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return t;
}
