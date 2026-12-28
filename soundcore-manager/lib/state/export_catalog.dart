import '../l10n/app_l10n.dart';
import '../protocol/models.dart';

/// Pure ordering/deduplication helpers for device and local recording lists.
class ExportCatalog {
  ExportCatalog._();

  static final RegExp _supportedName = RegExp(
    r'^\d+(?:_[^/\\]+)?\.(?:wav|opus(?:\.bin)?)$',
  );

  static bool isSupportedExportPath(String path) =>
      isSupportedExportName(path.split('/').last);

  /// [isSupportedExportPath] for a file name that is already split out of its
  /// directory path.
  static bool isSupportedExportName(String name) => _supportedName.hasMatch(name);

  /// Whether [path] is the still-encrypted Wi-Fi fallback.
  ///
  /// `.opus.bin` stays in the catalogue on purpose: it is the only entry point
  /// for explicitly deleting or diagnosing that artifact. It must never be
  /// treated as a playable/downloadable local recording, though; callers use
  /// this predicate to label it and to refuse playback.
  static bool isEncryptedRawPath(String path) =>
      _suffixForPath(path) == '.opus.bin';

  static final RegExp _leadingId = RegExp(r'^(\d+)');

  static int? fileIdFromPath(String path) {
    final name = path.split('/').last;
    final match = _leadingId.firstMatch(name);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  static String? _suffixForPath(String path) {
    final name = path.split('/').last;
    for (final suffix in const ['.opus.bin', '.opus', '.wav']) {
      if (name.endsWith(suffix)) return suffix;
    }
    return null;
  }

  static final RegExp _unsafeLabelChars = RegExp(r'[\\/:*?"<>|\x00-\x1f]');

  /// Validates a user-entered label against the filename rules.
  ///
  /// Returns the user-facing error, or null when [label] is valid. This is the
  /// single source of truth for the rename dialog preview AND the on-disk
  /// rename path.
  static String? validateLabel(String label, {AppLocalizations? l10n}) {
    final l = l10n ?? AppL10n.current;
    final trimmed = label.trim();
    if (trimmed.isEmpty) return l.exportLabelEmpty;
    // Keep the historical limit: String.length counts UTF-16 code units
    // (an emoji counts as 2), not runes.
    if (trimmed.length > 100) return l.exportLabelTooLong;
    if (_unsafeLabelChars.hasMatch(trimmed)) {
      return l.exportLabelInvalidChars;
    }
    return null;
  }

  /// Builds a user-friendly filename while retaining the leading device file
  /// id used to match the recording with the device inventory.
  static String renamedFileName(
    String path,
    String label, {
    AppLocalizations? l10n,
  }) {
    final l = l10n ?? AppL10n.current;
    final name = path.split('/').last;
    final id = fileIdFromPath(path);
    if (id == null) throw ArgumentError(l.errorUnknownRecordingId);

    final suffix = _suffixForPath(name);
    if (suffix == null) throw ArgumentError(l.exportUnsupportedFormat);
    final error = validateLabel(label, l10n: l);
    if (error != null) throw ArgumentError(error);
    return '${id}_${label.trim()}$suffix';
  }

  static String editableLabelFromPath(String path) {
    final name = path.split('/').last;
    final id = fileIdFromPath(path);
    if (id == null) return name;
    final suffix = _suffixForPath(name);
    if (suffix == null) return name;
    final stem = name.substring(0, name.length - suffix.length);
    final prefix = '${id}_';
    return stem.startsWith(prefix) ? stem.substring(prefix.length) : '';
  }

  /// One local row per recording, ordered by the timestamp-shaped file id.
  ///
  /// When [rank] is supplied, a higher rank wins for the same id and equal
  /// ranks fall back to the historical preference; without it the fold is
  /// exactly the historical one.
  static List<String> newestPathsFirst(
    Iterable<String> paths, {
    int Function(String path)? rank,
  }) {
    final byId = <int, String>{};
    final ranks = <String, int>{};
    final withoutId = <String>{};
    for (final path in paths) {
      final id = fileIdFromPath(path);
      if (id == null) {
        withoutId.add(path);
        continue;
      }
      final candidateRank = rank == null ? 0 : rank(path);
      final current = byId[id];
      if (current == null ||
          (rank != null
              ? _preferRanked(path, candidateRank, current, ranks[current]!)
              : _prefer(path, current))) {
        byId[id] = path;
        if (rank != null) ranks[path] = candidateRank;
      }
    }

    final ids = byId.keys.toList()..sort((a, b) => b.compareTo(a));
    final fallback = withoutId.toList()..sort((a, b) => b.compareTo(a));
    return [...ids.map((id) => byId[id]!), ...fallback];
  }

  static bool _preferRanked(
    String candidate,
    int candidateRank,
    String current,
    int currentRank,
  ) {
    if (candidateRank != currentRank) return candidateRank > currentRank;
    return _prefer(candidate, current);
  }

  static List<OfflineFileEntry> unexportedNewestFirst(
    Iterable<OfflineFileEntry> deviceFiles,
    Set<int> exportedIds,
  ) {
    final missing = deviceFiles
        .where((file) => !exportedIds.contains(file.fileId))
        .toList();
    missing.sort((a, b) {
      final aTime = a.endTime ?? a.fileId;
      final bTime = b.endTime ?? b.fileId;
      return bTime.compareTo(aTime);
    });
    return missing;
  }

  static bool _prefer(String candidate, String current) {
    final candidatePlayable = candidate.endsWith('.wav');
    final currentPlayable = current.endsWith('.wav');
    if (candidatePlayable != currentPlayable) return candidatePlayable;
    final candidateRaw = candidate.endsWith('.opus.bin');
    final currentRaw = current.endsWith('.opus.bin');
    if (candidateRaw != currentRaw) return !candidateRaw;
    return candidate.compareTo(current) > 0;
  }
}
