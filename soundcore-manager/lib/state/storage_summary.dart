import '../l10n/app_l10n.dart';

/// Inventory of supported `.wav` files in the exports directory.
///
/// [reclaimableBytes] only counts WAVs whose raw Opus is still beside them and
/// whose header/size was proven by `WavCleanup`; [bytes] covers every WAV.
/// [opusBytes]/[incompleteBytes] are read-only companions so the cleanup sheet
/// can show what the WAV cleanup does and does not account for.
class WavStorageBreakdown {
  const WavStorageBreakdown({
    this.count = 0,
    this.bytes = 0,
    this.reclaimableCount = 0,
    this.reclaimableBytes = 0,
    this.opusCount = 0,
    this.opusBytes = 0,
    this.incompleteCount = 0,
    this.incompleteBytes = 0,
    this.partialWavCount = 0,
    this.partialWavBytes = 0,
  });

  static const WavStorageBreakdown empty = WavStorageBreakdown();

  final int count;
  final int bytes;
  final int reclaimableCount;
  final int reclaimableBytes;

  /// Canonical `<id>[_label].opus` files (raw frame streams).
  final int opusCount;
  final int opusBytes;

  /// `.opus.incomplete` / `.opus.part` leftovers; statistics only.
  final int incompleteCount;
  final int incompleteBytes;

  /// `.wav.part` leftovers from an interrupted WAV conversion; statistics
  /// only. The separate stale-partial cleanup may delete old ones.
  final int partialWavCount;
  final int partialWavBytes;

  /// WAV + canonical Opus + incomplete Opus + partial WAV, matching
  /// `WavCleanupPlan.trackedBytes`. Never `.opus.bin`/`.ogg`/markers.
  int get trackedBytes => bytes + opusBytes + incompleteBytes + partialWavBytes;

  bool get hasFiles => count > 0;
  bool get hasReclaimable => reclaimableCount > 0;
}

/// Snapshot of device + local storage shown above the recording library.
///
/// Pure value object: the controller fills in the fields (device sizes are
/// null while disconnected) and the labels are formatted here.
class StorageSummary {
  const StorageSummary({
    required this.deviceUsedKb,
    required this.deviceTotalKb,
    required this.localCount,
    required this.localBytes,
    required this.pendingDeletes,
    required this.autoDeleteEnabled,
    this.wav = WavStorageBreakdown.empty,
    this.deviceRefreshing = false,
  });

  final int? deviceUsedKb;
  final int? deviceTotalKb;
  final int localCount;
  final int localBytes;
  final int pendingDeletes;
  final bool autoDeleteEnabled;
  final WavStorageBreakdown wav;

  /// Whether a post-delete storage refresh is still waiting for fresh device
  /// info; the storage line shows an explicit updating label instead of the
  /// stale capacity figure.
  final bool deviceRefreshing;

  /// `1.2 GB / 8.0 GB`, or `—` when the device inventory is unknown.
  String get deviceLabel {
    final used = deviceUsedKb;
    final total = deviceTotalKb;
    if (used == null || total == null) return '—';
    final boundedTotal = total < 0 ? 0 : total;
    final boundedUsed = used.clamp(0, boundedTotal);
    return '${_formatKb(boundedUsed)} / ${_formatKb(boundedTotal)}';
  }

  /// [deviceLabel] unless a post-delete refresh is pending, in which case the
  /// localized updating copy is shown.
  String deviceLabelFor(AppLocalizations l) =>
      deviceRefreshing ? l.libraryStorageUpdating : deviceLabel;

  /// `12 个 · 45.6 MB`, in [AppL10n.current].
  String get localLabel => localLabelFor(AppL10n.current);

  /// Localized projection of [localLabel] for an explicit [l].
  String localLabelFor(AppLocalizations l) =>
      l.storageLocalSummary(localCount, _formatBytes(localBytes));

  /// `待自动删除 2`, in [AppL10n.current].
  String get pendingLabel => pendingLabelFor(AppL10n.current);

  /// Localized projection of [pendingLabel] for an explicit [l].
  String pendingLabelFor(AppLocalizations l) =>
      l.storagePendingDeleteLabel(pendingDeletes);

  /// `WAV 9 · 可清理约 1.8 GB`, in [AppL10n.current].
  String get wavLabel => wavLabelFor(AppL10n.current);

  /// Localized projection of [wavLabel] for an explicit [l].
  String wavLabelFor(AppLocalizations l) =>
      l.storageWavSummary(wav.count, _formatBytes(wav.reclaimableBytes));

  static String _formatKb(int kb) {
    if (kb >= 1024 * 1024) {
      return '${(kb / (1024 * 1024)).toStringAsFixed(1)} GB';
    }
    if (kb >= 1024) return '${(kb / 1024).toStringAsFixed(1)} MB';
    if (kb <= 0) return '0 MB';
    return '$kb KB';
  }

  /// Shared byte formatter for the storage strip and cleanup result copy.
  static String formatBytes(int bytes) => _formatBytes(bytes);

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}
