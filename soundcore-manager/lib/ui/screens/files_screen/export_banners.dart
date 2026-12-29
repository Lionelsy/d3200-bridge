part of '../files_screen.dart';

/// Full text for the header error card. The card itself is capped at three
/// lines so a long backend message cannot push the library out of view; this
/// dialog keeps the complete message scrollable.
Future<void> _showFilesErrorDetails(BuildContext context, String message) {
  final l = context.l10n;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      title: Text(l.libraryErrorDetailsTitle),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.4,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('files-error-details-scroll'),
          child: SelectableText(
            message,
            key: const ValueKey('files-error-details'),
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(l.commonClose),
        ),
      ],
    ),
  );
}

class _ExportBanner extends StatelessWidget {
  const _ExportBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final l = context.l10n;
    final p = c.exportProgress;
    if (p.phase == ExportPhase.idle) return const SizedBox.shrink();

    final verifying = c.wifiExportVerifying;
    final s = c.wifiExportResultSummary;

    Color color;
    IconData icon;
    if (verifying) {
      color = context.appColors.accent;
      icon = Icons.hourglass_top_rounded;
    } else if (p.phase == ExportPhase.error ||
        (p.phase == ExportPhase.done &&
            c.wifiExportVerified &&
            s.kind == WifiExportResultKind.failed)) {
      color = context.appColors.coral;
      icon = Icons.error_outline_rounded;
    } else if (p.phase == ExportPhase.done &&
        c.wifiExportVerified &&
        s.kind == WifiExportResultKind.allSaved) {
      color = context.appColors.mint;
      icon = Icons.check_circle_outline_rounded;
    } else if (p.phase == ExportPhase.done &&
        c.wifiExportVerified &&
        s.kind == WifiExportResultKind.partial) {
      color = context.appColors.amber;
      icon = Icons.warning_amber_rounded;
    } else if (p.phase == ExportPhase.awaitJoin) {
      color = context.appColors.amber;
      icon = Icons.wifi_rounded;
    } else {
      color = context.appColors.accent;
      icon = Icons.cloud_download_rounded;
    }

    // The Wi‑Fi service emits `done` with raw `savedPaths` before the
    // controller has converted and byte-verified them. Never render that raw
    // list as saved: until verification finishes show a neutral checking line,
    // afterwards trust only `wifiExportSavedPaths`.
    final savedPaths = c.wifiExportVerified
        ? c.wifiExportSavedPaths
        : const <String>[];
    final savedNames = savedPaths
        .take(3)
        .map((e) => e.split('/').last)
        .join(', ');
    final savedText = savedPaths.length > 3
        ? l.libraryExportSavedPathsMore(savedNames, savedPaths.length)
        : l.libraryExportSavedPaths(savedNames);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final progressValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    final String title;
    if (verifying) {
      title = l.libraryVerifyingIntegrity;
    } else if (p.phase == ExportPhase.error ||
        (p.phase == ExportPhase.done &&
            c.wifiExportVerified &&
            s.kind == WifiExportResultKind.failed)) {
      // An all-rejected transfer sets phase=error while the controller's
      // message still reports a completed transfer with no usable files.
      // Never echo a completion word for a failed transfer; the error line
      // below carries the detail.
      title = l.libraryExportIncomplete;
    } else if (p.phase == ExportPhase.done &&
        c.wifiExportVerified &&
        s.kind == WifiExportResultKind.partial) {
      title = _wifiResultTitle(l, s);
    } else {
      // All saved (and the in-progress phases): the controller's own message.
      title = p.message.isNotEmpty ? p.message : p.phase.name;
    }

    return SurfaceCard(
      key: const ValueKey('files-export-banner'),
      borderColor: color.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: context.appColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
              if (p.phase == ExportPhase.done || p.phase == ExportPhase.error)
                IconButton(
                  tooltip: l.commonClose,
                  onPressed: c.clearExportState,
                  icon: const Icon(Icons.close, size: 18),
                  color: context.appColors.textMuted,
                )
              else if (p.phase != ExportPhase.idle)
                TextButton(
                  onPressed: c.cancelWifiExport,
                  child: Text(l.commonCancel),
                ),
            ],
          ),
          if (p.phase == ExportPhase.transferring ||
              p.phase == ExportPhase.connectingWs) ...[
            const SizedBox(height: 10),
            if (!reduceMotion || progressValue != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: progressValue,
                  minHeight: 6,
                  backgroundColor: context.appColors.border,
                  color: color,
                ),
              ),
            const SizedBox(height: 6),
            Text(
              p.totalFiles > 0
                  ? _exportFileProgressText(
                      l,
                      p,
                      current:
                          p.currentFileIndex.clamp(0, p.totalFiles) +
                          (p.phase == ExportPhase.transferring &&
                                  p.currentFileIndex < p.totalFiles
                              ? 1
                              : 0),
                    )
                  : '',
              style: TextStyle(
                color: context.appColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ],
          if (!verifying &&
              p.phase == ExportPhase.done &&
              p.autoJoinStage != null &&
              (p.autoJoinStage == WifiAutoJoinStage.restored ||
                  p.autoJoinStage == WifiAutoJoinStage.left ||
                  p.autoJoinStage == WifiAutoJoinStage.attention)) ...[
            const SizedBox(height: 6),
            Text(
              p.autoJoinStage == WifiAutoJoinStage.attention
                  ? (c.wifiHotspotRestoreUnconfirmed
                        ? l.wifiSheetNetworkAttentionRestore
                        : l.wifiSheetNetworkAttention)
                  : p.autoJoinStage == WifiAutoJoinStage.restored
                  ? l.wifiSheetNetworkRestored
                  : l.wifiSheetNetworkLeftHotspot,
              key: const ValueKey('files-export-network-status'),
              style: TextStyle(
                color: p.autoJoinStage == WifiAutoJoinStage.attention
                    ? context.appColors.amber
                    : context.appColors.mint,
                fontSize: 12,
              ),
            ),
          ],
          if (savedPaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Tooltip(
              message: savedText,
              excludeFromSemantics: true,
              child: Text(
                savedText,
                key: const ValueKey('files-export-saved-paths'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            ),
          ],
          if (!verifying && p.error != null) ...[
            const SizedBox(height: 6),
            Tooltip(
              message: p.error!,
              excludeFromSemantics: true,
              child: Text(
                p.error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.appColors.coral, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Home/Files banner after startup recovered an interrupted hotspot session.
class _HotspotRecoveryBanner extends StatelessWidget {
  const _HotspotRecoveryBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final l = context.l10n;
    final notice = c.wifiHotspotRecoveryNotice;
    if (notice == null) return const SizedBox.shrink();
    final message = notice == WifiHotspotRecoveryNotice.restored
        ? l.wifiStartupRecoveryRestoredNotice
        : l.wifiStartupRecoveryLeftNotice;
    return SurfaceCard(
      key: const ValueKey('files-hotspot-recovery-banner'),
      borderColor: context.appColors.mint.withValues(alpha: 0.55),
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.check_circle_outline_rounded,
            color: context.appColors.mint,
            size: 18,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              key: const ValueKey('files-hotspot-recovery-message'),
              style: TextStyle(
                color: context.appColors.textPrimary,
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('files-hotspot-recovery-dismiss'),
            tooltip: l.commonClose,
            onPressed: c.dismissWifiHotspotRecoveryNotice,
            icon: const Icon(Icons.close, size: 18),
            color: context.appColors.textMuted,
          ),
        ],
      ),
    );
  }
}

/// Home/Files banner for an unfinished hotspot cleanup (still on the device
/// hotspot or the previous network could not be confirmed).
class _HotspotAttentionBanner extends StatelessWidget {
  const _HotspotAttentionBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final l = context.l10n;
    if (!c.wifiHotspotNeedsAttention) return const SizedBox.shrink();
    return SurfaceCard(
      key: const ValueKey('files-hotspot-attention-banner'),
      borderColor: context.appColors.amber.withValues(alpha: 0.55),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.warning_amber_rounded,
                color: context.appColors.amber,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  c.wifiHotspotRestoreUnconfirmed
                      ? l.wifiSheetNetworkAttentionRestore
                      : l.wifiSheetNetworkAttention,
                  style: TextStyle(
                    color: context.appColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: AccentButton(
                  key: const ValueKey('files-hotspot-attention-retry'),
                  label: l.wifiSheetRetryLeave,
                  icon: Icons.refresh_rounded,
                  filled: false,
                  wrapLabel: true,
                  onPressed: () {
                    unawaited(c.retryWifiHotspotCleanup());
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AccentButton(
                  key: const ValueKey('files-hotspot-attention-settings'),
                  label: l.wifiSheetOpenWifiSettings,
                  icon: Icons.settings_rounded,
                  filled: false,
                  wrapLabel: true,
                  onPressed: () {
                    unawaited(_openWifiSettingsFrom(context));
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

const _pendingBannerKey = ValueKey('files-pending-export-banner');
const _pendingContinueKey = ValueKey('files-pending-export-continue');
const _pendingDiscardKey = ValueKey('files-pending-export-discard');
const _pendingCancelKey = ValueKey('files-pending-export-cancel');
const _pendingBlockedKey = ValueKey('files-pending-export-blocked');
const _pendingErrorKey = ValueKey('files-pending-export-error');
const _pendingVerifyingKey = ValueKey('files-pending-export-verifying');
const _pendingStatusKey = ValueKey('files-pending-export-status');

/// Action failures shown inside the pending-export banner.
///
/// Stored as a structured kind (plus an optional detail string) instead of a
/// localized message, so the banner renders the current locale at build time.
enum _PendingActionError {
  continueFailed,
  manualContinueFailed,
  discardFailed,
  discardWithDetail,
  cancelFailedWithDetail,
}

bool _isAutoJoinProgress(ExportProgress p) =>
    p.phase == ExportPhase.awaitJoin && p.autoJoinStage != null;

String? _continueBlockedReason(
  RecorderController c,
  ExportProgress p,
  AppLocalizations l,
) {
  if (p.phase == ExportPhase.done && !c.wifiExportVerified) {
    return l.libraryVerifyingIntegrity;
  }
  if (!c.connected) return l.libraryContinueBlockedNotConnected;
  if (c.deviceTakeMayBeOpen) return l.libraryBlockedTakeUnknown;
  if (c.recording ||
      c.recordingPaused ||
      c.realtimeState.active ||
      c.fileProcessingBusy) {
    return l.libraryContinueBlockedRecording;
  }
  if (c.bleBatchDownloadActive ||
      c.downloadingFileId != null ||
      c.autoTransferActive) {
    return l.libraryContinueBlockedTransfer;
  }
  if (c.isWifiExportSession || c.isExporting) {
    return l.libraryContinueBlockedExport;
  }
  if (c.phase == AppPhase.busy) return l.libraryContinueBlockedDeviceBusy;
  return null;
}

/// Formats the `文件 a / b` progress line, with byte counts when known.
String _exportFileProgressText(
  AppLocalizations l,
  ExportProgress p, {
  required int current,
}) {
  if (p.bytesExpected > 0) {
    return l.libraryFileProgressWithBytes(
      current,
      p.totalFiles,
      (p.bytesReceived / 1024).toStringAsFixed(1),
      (p.bytesExpected / 1024).toStringAsFixed(1),
    );
  }
  return l.libraryFileProgress(current, p.totalFiles);
}

/// Keyed message slot so finders and accessibility can target the wrapper
/// while the visible line stays a plain [Text].
Widget _pendingMessage(Key key, String text, {TextStyle? style}) {
  return Column(
    key: key,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [Text(text, style: style)],
  );
}

/// Resume entry for a previously interrupted batch export.
///
/// The banner stays local to the library header: it reads the controller's
/// pending flag and progress through the parent rebuild and never adds its
/// own timers, streams or listeners. Every visible state keeps at least one
/// working exit (continue / discard / cancel).
class _PendingExportBanner extends StatefulWidget {
  const _PendingExportBanner({required this.controller});

  final RecorderController controller;

  @override
  State<_PendingExportBanner> createState() => _PendingExportBannerState();
}

class _PendingExportBannerState extends State<_PendingExportBanner> {
  Future<void>? _pendingContinueFuture;
  Future<void>? _manualContinueFuture;
  bool _continueWasAccepted = false;
  ExportProgress? _continueBaselineProgress;
  AppPhase? _continueBaselinePhase;
  bool _discarding = false;
  bool _cancelling = false;
  _PendingActionError? _actionError;
  String? _actionErrorDetail;

  void _clearActionError() {
    _actionError = null;
    _actionErrorDetail = null;
  }

  String? _actionErrorText(AppLocalizations l) {
    final detail = _actionErrorDetail ?? '';
    return switch (_actionError) {
      null => null,
      _PendingActionError.continueFailed => l.libraryPendingContinueFailed,
      _PendingActionError.manualContinueFailed =>
        l.libraryPendingManualContinueFailed,
      _PendingActionError.discardFailed => l.libraryPendingDiscardFailed,
      _PendingActionError.discardWithDetail =>
        l.libraryPendingDiscardFailedWithDetail(detail),
      _PendingActionError.cancelFailedWithDetail => l.libraryCancelExportFailed(
        detail,
      ),
    };
  }

  @override
  void didUpdateWidget(covariant _PendingExportBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final c = widget.controller;
    if (_pendingContinueFuture == null) {
      // An accepted pending continue may only keep the stale manual-wait
      // fallback while its own auto-join progress still stands. Any other
      // progress (for example a brand-new export starting with openingSoftAp
      // and entering the same auto hotspot wait) owns a fresh run and must
      // not inherit that acceptance.
      if (!_isAutoJoinProgress(c.exportProgress)) {
        _continueWasAccepted = false;
      }
    } else if (!_continueWasAccepted) {
      if (!identical(c.exportProgress, _continueBaselineProgress) ||
          c.phase != _continueBaselinePhase) {
        _continueWasAccepted = true;
      }
    }
  }

  void _startContinue() {
    final c = widget.controller;
    if (_pendingContinueFuture != null || _discarding || _cancelling) return;
    setState(_clearActionError);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    _continueBaselineProgress = baselineProgress;
    _continueBaselinePhase = baselinePhase;
    _continueWasAccepted = false;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continuePendingWifiExport();
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_pendingContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      final accepted = _continueWasAccepted || finalChanged;
      if (!mounted) return;
      setState(() {
        _pendingContinueFuture = null;
        if (finalChanged) _continueWasAccepted = true;
        if (failed ||
            (!accepted &&
                c.hasPendingWifiExport &&
                !c.isWifiExportSession &&
                !c.isExporting)) {
          _actionError = _PendingActionError.continueFailed;
        }
      });
    });
    setState(() {
      _pendingContinueFuture = tracked;
    });
  }

  void _startManualContinue() {
    final c = widget.controller;
    if (_manualContinueFuture != null || _discarding || _cancelling) return;
    setState(_clearActionError);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continueWifiExport().then<void>((_) {});
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_manualContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      if (!mounted) return;
      setState(() {
        _manualContinueFuture = null;
        if (failed || !finalChanged) {
          _actionError = _PendingActionError.manualContinueFailed;
        }
      });
    });
    setState(() {
      _manualContinueFuture = tracked;
    });
  }

  Future<void> _cancelBusy() async {
    if (_cancelling || _discarding) return;
    final c = widget.controller;
    setState(() {
      _cancelling = true;
      _clearActionError();
    });
    try {
      await c.cancelWifiExport();
    } catch (e) {
      if (mounted) {
        setState(() {
          _actionError = _PendingActionError.cancelFailedWithDetail;
          _actionErrorDetail = '$e';
        });
      }
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  Future<void> _discardPending() async {
    if (_discarding || _cancelling) return;
    final c = widget.controller;
    setState(() {
      _discarding = true;
      _clearActionError();
    });
    final pendingFuture = _pendingContinueFuture;
    final manualFuture = _manualContinueFuture;
    final hadLiveSession = c.isWifiExportSession || c.isExporting;
    final active =
        pendingFuture != null || manualFuture != null || hadLiveSession;
    if (active) {
      try {
        await c.cancelWifiExport();
      } catch (_) {}
    }
    // A pending continue that has not published an export session yet (for
    // example, it is still awaiting the encryption handshake) has nothing
    // live to drain once cancelWifiExport invalidated its run. Waiting for
    // its future here would hold discard behind that handshake timeout and
    // leave the banner without a usable exit.
    final drainPendingContinue =
        pendingFuture != null && (hadLiveSession || manualFuture != null);
    final futuresToDrain = <Future<void>>[
      if (drainPendingContinue) pendingFuture,
      ?manualFuture,
    ];
    for (final future in futuresToDrain) {
      try {
        await future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (drainPendingContinue &&
        identical(_pendingContinueFuture, pendingFuture) &&
        (c.isWifiExportSession || c.isExporting || c.phase == AppPhase.busy)) {
      try {
        await c.cancelWifiExport();
        await pendingFuture.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    for (var i = 0; i < 4; i++) {
      if (!c.isWifiExportSession && !c.isExporting) break;
      await Future<void>.microtask(() {});
    }
    Object? lastError;
    Future<bool> attempt() async {
      try {
        await c.discardPendingWifiExport();
      } catch (e) {
        lastError = e;
      }
      return !c.hasPendingWifiExport;
    }

    var cleared = await attempt();
    if (!cleared) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      cleared = await attempt();
    }
    if (!mounted) return;
    setState(() {
      _discarding = false;
      if (!cleared) {
        if (lastError == null) {
          _actionError = _PendingActionError.discardFailed;
          _actionErrorDetail = null;
        } else {
          _actionError = _PendingActionError.discardWithDetail;
          _actionErrorDetail = '$lastError';
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final l = context.l10n;
    final p = c.exportProgress;
    final hasFuture =
        _pendingContinueFuture != null || _manualContinueFuture != null;
    final busyTransfer = c.isExporting;
    final autoJoinActive = _isAutoJoinProgress(p);
    final staleAuto = autoJoinActive && _continueWasAccepted && !hasFuture;
    final autoBusy = autoJoinActive && !staleAuto;
    final manualWait =
        !busyTransfer &&
        !autoBusy &&
        p.phase == ExportPhase.awaitJoin &&
        p.endpoint != null;
    final verifying =
        !busyTransfer &&
        !autoBusy &&
        hasFuture &&
        p.phase == ExportPhase.done &&
        !c.wifiExportVerified;
    final manualBusy =
        !busyTransfer &&
        !autoBusy &&
        !verifying &&
        _manualContinueFuture != null;
    final preparing =
        !busyTransfer &&
        !autoBusy &&
        !manualWait &&
        !verifying &&
        !manualBusy &&
        hasFuture;
    final activeJobs =
        busyTransfer || autoBusy || manualBusy || verifying || preparing;
    final actionsLocked = _discarding || _cancelling;
    final showCancel = activeJobs ? !preparing : hasFuture;
    final blockedReason = hasFuture
        ? l.libraryContinuingExport
        : _continueBlockedReason(c, p, l);
    final errorText = _actionErrorText(l) ?? p.error;

    final bool continueEnabled;
    if (activeJobs) {
      continueEnabled = false;
    } else if (manualWait) {
      continueEnabled = _manualContinueFuture == null && !actionsLocked;
    } else {
      continueEnabled = blockedReason == null && !hasFuture && !actionsLocked;
    }
    final continueTooltip = !activeJobs && !manualWait && blockedReason != null
        ? blockedReason
        : null;

    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.sync_problem_rounded, color: context.appColors.amber, size: 20),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              l.libraryPendingExportTitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.xxs),
      Text(
        l.libraryPendingExportBody,
        style: TextStyle(
          color: context.appColors.textSecondary,
          fontSize: 12,
          height: 1.4,
        ),
      ),
    ];

    if (actionsLocked) {
      children.add(const SizedBox(height: AppSpacing.xs));
      children.add(
        Text(
          _discarding
              ? l.libraryDiscardingPendingPlan
              : l.libraryCancellingExport,
          key: _pendingStatusKey,
          style: TextStyle(color: context.appColors.textSecondary, fontSize: 12),
        ),
      );
    } else if (activeJobs) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (verifying) {
        children.add(
          _pendingMessage(
            _pendingVerifyingKey,
            l.libraryVerifyingIntegrity,
            style: TextStyle(
              color: context.appColors.amber,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        );
        if (p.message.isNotEmpty && !p.verifyingIntegrity) {
          children.add(const SizedBox(height: AppSpacing.xxs));
          children.add(
            Text(
              p.message,
              style: TextStyle(
                color: context.appColors.textSecondary,
                fontSize: 12,
              ),
            ),
          );
        }
      } else if (preparing) {
        children.add(
          Text(
            l.libraryPreparingResumeExport,
            style: TextStyle(color: context.appColors.textSecondary, fontSize: 12),
          ),
        );
      } else {
        children.add(
          Text(
            p.message.isNotEmpty ? p.message : l.libraryContinuingExport,
            style: TextStyle(
              color: context.appColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
        if (p.phase == ExportPhase.transferring) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: p.batchFraction,
                minHeight: 6,
                backgroundColor: context.appColors.border,
                color: context.appColors.accent,
              ),
            ),
          );
          if (p.totalFiles > 0) {
            children.add(const SizedBox(height: AppSpacing.xxs));
            children.add(
              Text(
                _exportFileProgressText(
                  l,
                  p,
                  current:
                      p.currentFileIndex.clamp(0, p.totalFiles) +
                      (p.currentFileIndex < p.totalFiles ? 1 : 0),
                ),
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            );
          }
        }
        if (errorText != null) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            _pendingMessage(
              _pendingErrorKey,
              errorText,
              style: TextStyle(color: context.appColors.coral, fontSize: 12),
            ),
          );
        }
      }
    } else if (manualWait) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (p.message.isNotEmpty) {
        children.add(
          _pendingMessage(
            _pendingStatusKey,
            p.message,
            style: TextStyle(
              color: context.appColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
      }
      final ssid = p.ssid;
      final password = p.password;
      if (ssid != null || password != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              if (ssid != null)
                Text(
                  l.libraryPendingSsidValue(ssid),
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              if (password != null)
                Text(
                  l.libraryPendingPasswordValue(password),
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        );
      }
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: TextStyle(color: context.appColors.coral, fontSize: 12),
          ),
        );
      }
    } else {
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: TextStyle(color: context.appColors.coral, fontSize: 12),
          ),
        );
      }
      if (blockedReason != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingBlockedKey,
            blockedReason,
            style: TextStyle(
              color: context.appColors.textSecondary,
              fontSize: 12,
            ),
          ),
        );
      }
    }

    children.add(const SizedBox(height: AppSpacing.sm));
    children.add(
      Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          AccentButton(
            key: _pendingContinueKey,
            label: l.libraryContinue,
            height: AppLayout.controlMd,
            expand: false,
            tooltip: continueTooltip,
            onPressed: continueEnabled
                ? (manualWait ? _startManualContinue : _startContinue)
                : null,
          ),
          AccentButton(
            key: _pendingDiscardKey,
            label: l.libraryDiscard,
            height: AppLayout.controlMd,
            expand: false,
            filled: false,
            color: context.appColors.textMuted,
            onPressed: actionsLocked ? null : _discardPending,
          ),
          if (showCancel)
            AccentButton(
              key: _pendingCancelKey,
              label: l.commonCancel,
              height: AppLayout.controlMd,
              expand: false,
              filled: false,
              color: context.appColors.textMuted,
              onPressed: actionsLocked ? null : _cancelBusy,
            ),
        ],
      ),
    );

    return SurfaceCard(
      key: _pendingBannerKey,
      borderColor: context.appColors.amber.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}
