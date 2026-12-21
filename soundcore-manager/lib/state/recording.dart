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
  });

  /// Legacy enum value for pre-existing records, or a provider id string for
  /// transcripts written by the profile ASR hub.
  final Object provider;
  final String? sourceLanguage;
  final int revision;

  String get providerId =>
      provider is SttProvider ? (provider as SttProvider).name : '$provider';

  Map<String, Object?> toJson() => {
    'provider': providerId,
    'sourceLanguage': sourceLanguage,
    'revision': revision,
  };

  static const Set<String> _knownProviderIds = <String>{
    AsrProviderIds.openAi,
    AsrProviderIds.inference,
    AsrProviderIds.doubaoStream,
    AsrProviderIds.xfyunIat,
    AsrProviderIds.xfyunLfasr,
    AsrProviderIds.xfyunRtasr,
    AsrProviderIds.dashscopeParaformer,
    AsrProviderIds.dashscopeQwenAsr,
    AsrProviderIds.deepgramNova,
    AsrProviderIds.elevenLabsScribe,
    AsrProviderIds.togetherRealtime,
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
