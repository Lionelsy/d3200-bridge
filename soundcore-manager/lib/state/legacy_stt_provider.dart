/// Provider names persisted in historical `transcripts.json` metadata.
///
/// All speech-to-text providers were removed; this enum survives only so old
/// `TranscriptMetadata` / `RecordingTranslation` records can be decoded and
/// re-encoded without changing the on-disk schema. It must not be used to
/// start new transcriptions or to select a provider in the UI.
enum SttProvider {
  apple,
  soniox,
  moss;

  /// Parse a persisted provider name.
  ///
  /// Unknown or missing values yield null so callers can apply their own
  /// legacy default.
  static SttProvider? parse(Object? value) {
    for (final provider in values) {
      if (provider.name == value) return provider;
    }
    return null;
  }
}
