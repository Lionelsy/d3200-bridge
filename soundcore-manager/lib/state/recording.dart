import '../platform/asr_profile.dart';
import 'legacy_stt_provider.dart';

/// Navigation identity survives a live recording acquiring its file id/path.
class RecordingReference {
  const RecordingReference({this.sessionId, this.fileId, this.path})
    : assert(sessionId != null || fileId != null || path != null);

  final String? sessionId;
  final int? fileId;
  final String? path;
  String get key => sessionId != null
      ? 'session:$sessionId'
      : fileId != null
      ? 'file:$fileId'
      : 'path:$path';
}

/// Historical transcript metadata kept for read-only display.
///
/// `provider` is an on-disk schema field from when transcription existed; it is
/// preserved so old `transcripts.json` entries round-trip unchanged.
class TranscriptMetadata {
  const TranscriptMetadata({
    this.provider = SttProvider.soniox,
    this.sourceLanguage,
    this.revision = 0,
    this.partial = false,
  });

  /// Legacy enum value for pre-existing records, or a provider id string for
  /// transcripts written by the profile ASR hub.
  final Object provider;
  final String? sourceLanguage;
  final int revision;

  /// True when the latest result for this transcript was known to be incomplete
  /// (for example a truncated local-engine reply). Absent in old files means
  /// complete.
  final bool partial;

  String get providerId =>
      provider is SttProvider ? (provider as SttProvider).name : '$provider';

  Map<String, Object?> toJson() => {
    'provider': providerId,
    'sourceLanguage': sourceLanguage,
    'revision': revision,
    if (partial) 'partial': true,
  };

  static const Set<String> _knownProviderIds = <String>{
    AsrProviderIds.openAi,
    AsrProviderIds.inference,
    AsrProviderIds.doubaoStream,
    AsrProviderIds.xfyunIat,
    AsrProviderIds.xfyunLfasr,
    AsrProviderIds.xfyunRtasr,
  };

  factory TranscriptMetadata.fromJson(Map json) {
    final raw = json['provider'];
    final legacy = SttProvider.parse(raw);
    final Object provider =
        legacy ??
        (raw is String && _knownProviderIds.contains(raw)
            ? raw
            : SttProvider.soniox);
    return TranscriptMetadata(
      provider: provider,
      sourceLanguage: json['sourceLanguage'] is String
          ? json['sourceLanguage'] as String
          : null,
      revision: json['revision'] is int ? json['revision'] as int : 0,
      partial: json['partial'] == true,
    );
  }
}

/// A stored translation of a historical transcript. Read-only.
class RecordingTranslation {
  const RecordingTranslation({
    required this.text,
    required this.sourceLanguage,
    required this.targetLanguage,
    required this.provider,
    required this.sourceRevision,
  });

  final String text;
  final String sourceLanguage;
  final String targetLanguage;
  final SttProvider provider;
  final int sourceRevision;

  Map<String, Object?> toJson() => {
    'text': text,
    'sourceLanguage': sourceLanguage,
    'targetLanguage': targetLanguage,
    'provider': provider.name,
    'sourceRevision': sourceRevision,
  };

  static RecordingTranslation? decode(Object? value) {
    if (value is! Map ||
        value['text'] is! String ||
        value['sourceLanguage'] is! String ||
        value['targetLanguage'] is! String ||
        value['sourceRevision'] is! int) {
      return null;
    }
    if ((value['text'] as String).trim().isEmpty) return null;
    return RecordingTranslation(
      text: value['text'] as String,
      sourceLanguage: value['sourceLanguage'] as String,
      targetLanguage: value['targetLanguage'] as String,
      provider: SttProvider.parse(value['provider']) ?? SttProvider.apple,
      sourceRevision: value['sourceRevision'] as int,
    );
  }
}

/// One timestamped piece of a transcript (real-time session or offline
/// transcription). Times are milliseconds relative to the start of the audio.
class TranscriptSegment {
  TranscriptSegment({
    required this.startMs,
    required this.endMs,
    required String text,
  }) : text = text.trim() {
    if (startMs < 0) {
      throw ArgumentError.value(startMs, 'startMs', 'must be >= 0');
    }
    if (endMs < startMs) {
      throw ArgumentError.value(endMs, 'endMs', 'must be >= startMs');
    }
    if (this.text.isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be blank');
    }
  }

  final int startMs;
  final int endMs;
  final String text;

  Map<String, Object?> toJson() => <String, Object?>{
    'startMs': startMs,
    'endMs': endMs,
    'text': text,
  };

  /// Parses both the Dart persistence keys (`startMs`/`endMs`) and the local
  /// engine wire keys (`start_ms`/`end_ms`).
  factory TranscriptSegment.fromJson(Map json) {
    final start = json['startMs'] ?? json['start_ms'];
    final end = json['endMs'] ?? json['end_ms'];
    final text = json['text'];
    if (start is! int || end is! int || text is! String) {
      throw const FormatException('invalid transcript segment');
    }
    try {
      return TranscriptSegment(startMs: start, endMs: end, text: text);
    } on ArgumentError catch (error) {
      throw FormatException('invalid transcript segment: ${error.message}');
    }
  }

  /// Best-effort decoding for persisted / engine payloads: malformed entries
  /// are skipped instead of corrupting the whole transcript.
  static TranscriptSegment? tryDecode(Object? value) {
    if (value is! Map) return null;
    try {
      return TranscriptSegment.fromJson(value);
    } on FormatException {
      return null;
    }
  }

  static List<TranscriptSegment> decodeList(Object? value) {
    if (value is! List) return const <TranscriptSegment>[];
    final output = <TranscriptSegment>[];
    for (final item in value) {
      final segment = tryDecode(item);
      if (segment != null) output.add(segment);
    }
    return output;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptSegment &&
          other.startMs == startMs &&
          other.endMs == endMs &&
          other.text == text;

  @override
  int get hashCode => Object.hash(startMs, endMs, text);

  @override
  String toString() => 'TranscriptSegment($startMs-$endMs, $text)';
}

/// `mm:ss` (or `h:mm:ss` past one hour) display for a segment position.
String formatSegmentTimestamp(int ms) {
  final totalSeconds = ms <= 0 ? 0 : ms ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String two(int value) => value.toString().padLeft(2, '0');
  if (hours > 0) return '$hours:${two(minutes)}:${two(seconds)}';
  return '${two(minutes)}:${two(seconds)}';
}

bool _isAsciiWordCode(int code) =>
    (code >= 0x30 && code <= 0x39) ||
    (code >= 0x41 && code <= 0x5A) ||
    (code >= 0x61 && code <= 0x7A);

String _joinPlainPiece(String left, String right) {
  if (left.isEmpty) return right;
  if (right.isEmpty) return left;
  final last = left.codeUnitAt(left.length - 1);
  final first = right.codeUnitAt(0);
  final leftPunctuation =
      last == 0x2E || // .
      last == 0x2C || // ,
      last == 0x3B || // ;
      last == 0x3A || // :
      last == 0x21 || // !
      last == 0x3F; // ?
  if (_isAsciiWordCode(first) &&
      (_isAsciiWordCode(last) || leftPunctuation)) {
    return '$left $right';
  }
  return '$left$right';
}

/// Joins timestamped segments into clean plain text. A natural silence gap of
/// at least 2.5 s becomes a paragraph break; closer segments are concatenated
/// with the same ASCII-word spacing rule used for streaming joins.
String joinSegmentsToPlainText(List<TranscriptSegment> segments) {
  if (segments.isEmpty) return '';
  var output = '';
  TranscriptSegment? previous;
  for (final segment in segments) {
    final text = segment.text.trim();
    if (text.isEmpty) continue;
    if (previous != null) {
      final gap = segment.startMs - previous.endMs;
      if (gap >= 2500) {
        output = '$output\n\n$text';
      } else {
        output = _joinPlainPiece(output, text);
      }
    } else {
      output = text;
    }
    previous = segment;
  }
  return output;
}

/// One `[mm:ss] text` line per segment, for "copy with timestamps".
String formatSegmentsWithTimestamps(List<TranscriptSegment> segments) {
  final lines = <String>[];
  for (final segment in segments) {
    final text = segment.text.trim();
    if (text.isEmpty) continue;
    lines.add('[${formatSegmentTimestamp(segment.startMs)}] $text');
  }
  return lines.join('\n');
}

const int _displayParagraphMinRunes = 120;
const int _displayParagraphMaxRunes = 180;

bool _isSentenceEndCode(int code, List<int> runes, int index) {
  if (code == 0x3002 || code == 0xFF01 || code == 0xFF1F || code == 0x21 || code == 0x3F) {
    return true;
  }
  if (code == 0x2E) {
    // ASCII period: only a sentence end at the end of text or before
    // whitespace. Decimal points like 3.14 are followed by a digit, so the
    // next-character check already keeps them intact.
    final next = index + 1 < runes.length ? runes[index + 1] : null;
    if (next != null &&
        next != 0x20 &&
        next != 0x09 &&
        next != 0x0A &&
        next != 0x0D) {
      return false;
    }
    return true;
  }
  return false;
}

bool _isClosingCode(int code) =>
    code == 0x201D || // ”
    code == 0x2019 || // ’
    code == 0x300D || // 」
    code == 0x300F || // 』
    code == 0xFF09 || // ）
    code == 0x29 || // )
    code == 0x3011 || // 】
    code == 0x5D || // ]
    code == 0x22 || // "
    code == 0x27 || // '
    code == 0x2026 || // …
    code == 0x3002 ||
    code == 0xFF01 ||
    code == 0xFF1F ||
    code == 0x21 ||
    code == 0x3F;

/// Prepares old plain-text recordings (those without stored segments) for
/// display. Text that already has newlines keeps its paragraphs; long
/// single-paragraph text is gently split at sentence-ending punctuation into
/// readable ~120-180 character paragraphs. The stored transcript is untouched.
List<String> splitPlainTextForDisplay(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const <String>[];
  if (trimmed.contains('\n')) {
    return <String>[
      for (final part in trimmed.split(RegExp(r'\n+')))
        if (part.trim().isNotEmpty) part.trim(),
    ];
  }
  final runes = trimmed.runes.toList();
  final sentences = <String>[];
  final buffer = StringBuffer();
  var index = 0;
  while (index < runes.length) {
    final code = runes[index];
    buffer.writeCharCode(code);
    if (_isSentenceEndCode(code, runes, index)) {
      while (index + 1 < runes.length &&
          _isClosingCode(runes[index + 1])) {
        index++;
        buffer.writeCharCode(runes[index]);
      }
      sentences.add(buffer.toString());
      buffer.clear();
    }
    index++;
  }
  if (buffer.isNotEmpty) sentences.add(buffer.toString());
  if (sentences.length <= 1) return <String>[trimmed];
  final paragraphs = <String>[];
  var current = '';
  var currentLength = 0;
  void flush() {
    final paragraph = current.trim();
    if (paragraph.isNotEmpty) paragraphs.add(paragraph);
    current = '';
    currentLength = 0;
  }

  for (final raw in sentences) {
    final sentence = raw.trim();
    if (sentence.isEmpty) continue;
    final length = sentence.runes.length;
    if (currentLength > 0 &&
        (currentLength >= _displayParagraphMinRunes ||
            currentLength + length > _displayParagraphMaxRunes)) {
      flush();
    }
    current = _joinPlainPiece(current, sentence);
    currentLength = current.runes.length;
  }
  flush();
  return paragraphs.isEmpty ? <String>[trimmed] : paragraphs;
}

/// UI-level take state for one recording row/detail/activity bar.
///
/// The controller-level "unknown" state (a dropped App take whose device file
/// may still be open) is not stored on [RecordingViewData]; callers combine it
/// with [RecordingViewData.takeState] in `ui/recording_presentation.dart`.
enum RecordingTakeState { live, paused, unknown, finalizing, none }

/// What the UI needs to render one recording.
///
/// Transcript text/translation here is historical and read-only; nothing in
/// this type starts or configures transcription.
class RecordingViewData {
  const RecordingViewData({
    required this.reference,
    required this.title,
    required this.text,
    this.path,
    this.translation,
    this.sourceLanguage,
    this.live = false,
    this.paused = false,
    this.audioLocked = false,
    this.finalizing = false,
    this.segments,
    this.liveDraftText,
    this.partial = false,
    this.liveTranscriptionIssueKey,
  });

  final RecordingReference reference;
  final String? path;
  final String title;
  final String text;
  final RecordingTranslation? translation;
  final String? sourceLanguage;
  final bool live;
  final bool paused;
  final bool audioLocked;

  /// The device session is still finalizing; editing/export waits for it.
  final bool finalizing;

  /// Timestamped segments for the current text, when available. Null for old
  /// recordings persisted before segments existed.
  final List<TranscriptSegment>? segments;

  /// In-progress streaming draft shown softly below completed live segments.
  final String? liveDraftText;

  /// True when the displayed transcript is a partial result and may be
  /// incomplete.
  final bool partial;

  /// ARB key of the local-engine error that prevented this recording's live
  /// transcription from producing a transcript, or null when none applies.
  ///
  /// Rendered as a generic saved-recording hint (the key itself is never
  /// shown); cleared once a transcript lands or the recording is deleted.
  final String? liveTranscriptionIssueKey;
}

extension RecordingViewDataTakeState on RecordingViewData {
  /// View-only take state, in the shared priority order.
  ///
  /// `unknown` outranks `finalizing` but is controller-owned; use
  /// `recordingTakeState(view, unknown: ...)` when that flag is available.
  RecordingTakeState get takeState {
    if (live) return RecordingTakeState.live;
    if (paused) return RecordingTakeState.paused;
    if (finalizing) return RecordingTakeState.finalizing;
    return RecordingTakeState.none;
  }
}
