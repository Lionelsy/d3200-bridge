import '../l10n/app_messages.dart';
import '../wifi/wifi_export_service.dart';

/// Structured result status of one file in a Wi-Fi export.
enum WifiExportFileStatus {
  integrityFailed,
  wavConversionFailed,
  ownershipUnconfirmed,
  missingOrUnusable,
}

/// One flagged file of a Wi-Fi export with its structured status.
class WifiExportFileOutcome {
  const WifiExportFileOutcome({required this.fileName, required this.status});

  /// Basename, identical string to `wifiExportRejectedPaths` entries.
  final String fileName;
  final WifiExportFileStatus status;

  @override
  bool operator ==(Object other) =>
      other is WifiExportFileOutcome &&
      other.fileName == fileName &&
      other.status == status;

  @override
  int get hashCode => Object.hash(fileName, status);
}

/// Overall kind of a Wi-Fi export result.
enum WifiExportResultKind { none, allSaved, partial, failed }

/// Visual severity of a Wi-Fi export result.
enum WifiExportResultTone { success, caution, error }

/// Next step suggested by a Wi-Fi export result.
enum WifiExportNextStep { none, retryExport, checkLibrary, originalsKept }

/// Pure, UI-independent summary of a Wi-Fi export result.
class WifiExportResultSummary {
  const WifiExportResultSummary({
    required this.kind,
    required this.tone,
    required this.savedCount,
    required this.unsavedCount,
    required this.attemptedCount,
    required this.diagnostics,
    required this.counts,
    required this.nextStep,
    required this.retryable,
    required this.networkStage,
    required this.restoreUnconfirmed,
    required this.detailText,
  });

  final WifiExportResultKind kind;
  final WifiExportResultTone tone;
  final int savedCount;
  final int unsavedCount;
  final int attemptedCount;
  final List<WifiExportFileOutcome> diagnostics;
  final Map<WifiExportFileStatus, int> counts;
  final WifiExportNextStep nextStep;
  final bool retryable;
  final WifiAutoJoinStage? networkStage;
  final bool restoreUnconfirmed;
  final String? detailText;

  int countOf(WifiExportFileStatus s) => counts[s] ?? 0;

  bool get hasDiagnostics => diagnostics.isNotEmpty;

  bool get hasIntegrityFailure =>
      countOf(WifiExportFileStatus.integrityFailed) > 0;

  bool get hasWavConversionFailure =>
      countOf(WifiExportFileStatus.wavConversionFailed) > 0;

  bool get hasOwnershipUnconfirmed =>
      countOf(WifiExportFileStatus.ownershipUnconfirmed) > 0;

  bool get hasMissingOrUnusable =>
      countOf(WifiExportFileStatus.missingOrUnusable) > 0;

  /// Headline error token selectable for this result, if any.
  UserMessage? get errorToken {
    if (hasOwnershipUnconfirmed) return M.exportOwnershipUnconfirmed;
    if (hasIntegrityFailure && hasWavConversionFailure) {
      return M.exportWavConversionPartial;
    }
    if (hasIntegrityFailure) return M.exportIntegrityFailed;
    if (hasMissingOrUnusable) return M.exportMissingOrUnusable;
    if (hasWavConversionFailure) return M.exportWavConversionFailed;
    if (diagnostics.isEmpty && savedCount == 0 && attemptedCount > 0) {
      return M.exportNoUsableFiles;
    }
    return null;
  }

  /// Export phase this result maps to.
  ExportPhase get resultPhase => savedCount == 0 && attemptedCount > 0
      ? ExportPhase.error
      : ExportPhase.done;

  /// Failure summary for a transfer whose verification never ran.
  static WifiExportResultSummary unverifiedFailure({
    required ExportProgress progress,
    required bool restoreUnconfirmed,
    String? errorMessage,
  }) {
    return WifiExportResultSummary(
      kind: WifiExportResultKind.failed,
      tone: WifiExportResultTone.error,
      savedCount: 0,
      unsavedCount: 0,
      attemptedCount: 0,
      diagnostics: const [],
      counts: const {},
      nextStep: WifiExportNextStep.retryExport,
      retryable: true,
      networkStage: _finalNetworkStage(progress.autoJoinStage),
      restoreUnconfirmed: restoreUnconfirmed,
      detailText: progress.error ?? errorMessage,
    );
  }
}

/// Builds the pure result summary for one Wi-Fi export run.
WifiExportResultSummary summarizeWifiExportResult({
  required bool verified,
  required int attemptedCount,
  required List<String> savedPaths,
  required List<String> rejectedPaths,
  required List<WifiExportFileOutcome> outcomes,
  required ExportProgress progress,
  required bool restoreUnconfirmed,
}) {
  final diagnostics = outcomes.isNotEmpty
      ? List<WifiExportFileOutcome>.unmodifiable(outcomes)
      : List<WifiExportFileOutcome>.unmodifiable([
          for (final name in rejectedPaths)
            WifiExportFileOutcome(
              fileName: name,
              status: WifiExportFileStatus.missingOrUnusable,
            ),
        ]);
  final savedCount = savedPaths.length;
  final frequency = <WifiExportFileStatus, int>{};
  for (final outcome in diagnostics) {
    frequency[outcome.status] = (frequency[outcome.status] ?? 0) + 1;
  }
  final counts = Map<WifiExportFileStatus, int>.unmodifiable(frequency);
  final integrity = frequency[WifiExportFileStatus.integrityFailed] ?? 0;
  final ownership = frequency[WifiExportFileStatus.ownershipUnconfirmed] ?? 0;
  final missing = frequency[WifiExportFileStatus.missingOrUnusable] ?? 0;
  final unsavedCount = integrity + ownership + missing;
  final WifiExportResultKind kind;
  if (verified && savedCount > 0 && diagnostics.isEmpty) {
    kind = WifiExportResultKind.allSaved;
  } else if (verified && savedCount > 0) {
    kind = WifiExportResultKind.partial;
  } else if (verified) {
    kind = WifiExportResultKind.failed;
  } else if (progress.phase == ExportPhase.error) {
    kind = WifiExportResultKind.failed;
  } else {
    kind = WifiExportResultKind.none;
  }
  final WifiExportResultTone tone;
  switch (kind) {
    case WifiExportResultKind.allSaved:
      tone = WifiExportResultTone.success;
    case WifiExportResultKind.none:
    case WifiExportResultKind.partial:
      tone = WifiExportResultTone.caution;
    case WifiExportResultKind.failed:
      tone = ownership > 0 && integrity == 0 && missing == 0
          ? WifiExportResultTone.caution
          : WifiExportResultTone.error;
  }
  final WifiExportNextStep nextStep;
  if (kind == WifiExportResultKind.none ||
      kind == WifiExportResultKind.allSaved) {
    nextStep = WifiExportNextStep.none;
  } else if (ownership > 0) {
    nextStep = WifiExportNextStep.checkLibrary;
  } else if (kind == WifiExportResultKind.partial && unsavedCount == 0) {
    nextStep = WifiExportNextStep.originalsKept;
  } else {
    nextStep = WifiExportNextStep.retryExport;
  }
  final retryable =
      (kind == WifiExportResultKind.partial ||
          kind == WifiExportResultKind.failed) &&
      ownership == 0 &&
      (diagnostics.isEmpty || unsavedCount > 0);
  // A failed transfer without per-file outcomes shows the transfer's own
  // error; a controller error message is never spliced in here.
  final detailText = kind == WifiExportResultKind.failed && diagnostics.isEmpty
      ? progress.error
      : null;
  return WifiExportResultSummary(
    kind: kind,
    tone: tone,
    savedCount: savedCount,
    unsavedCount: unsavedCount,
    attemptedCount: attemptedCount,
    diagnostics: diagnostics,
    counts: counts,
    nextStep: nextStep,
    retryable: retryable,
    networkStage: _finalNetworkStage(progress.autoJoinStage),
    restoreUnconfirmed: restoreUnconfirmed,
    detailText: detailText,
  );
}

/// Network outcome stages that are reported as the final network state.
WifiAutoJoinStage? _finalNetworkStage(WifiAutoJoinStage? stage) {
  switch (stage) {
    case WifiAutoJoinStage.restored:
    case WifiAutoJoinStage.left:
    case WifiAutoJoinStage.attention:
      return stage;
    case null:
    case WifiAutoJoinStage.starting:
    case WifiAutoJoinStage.joining:
    case WifiAutoJoinStage.connected:
    case WifiAutoJoinStage.leaving:
    case WifiAutoJoinStage.restoring:
      return null;
  }
}
